local t = require('luatest')
local server = require('luatest.server')

local g = t.group('index_build_vinyl_quota')

g.before_all(function(cg)
    cg.server = server:new({box_cfg = {
        vinyl_memory = 1024 * 1024, vinyl_timeout = 0.25, vinyl_cache = 0,
    }})
    cg.server:start()
end)

g.after_all(function(cg)
    cg.server:drop()
end)

g.after_each(function(cg)
    cg.server:exec(function()
        if t.tarantool.is_debug_build() then
            box.error.injection.set('ERRINJ_VY_BUILD_INSERT_COUNTDOWN', -1)
            box.error.injection.set('ERRINJ_VY_QUOTA_DELAY', false)
        end
        box.rollback()
        box.cfg{vinyl_timeout = 0.25}
        if box.space.other ~= nil then box.space.other:drop() end
        if box.space.test ~= nil then box.space.test:drop() end
        box.snapshot()
    end)
end)

g.test_batch_exceeds_quota = function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        local payload = string.rep('x', 600 * 1024)
        for i = 1, 2 do
            s:insert{i, i, payload}
            box.snapshot()
        end
        t.assert_equals(box.stat.vinyl().memory.level0, 0)
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
        t.assert_equals(s.index.sk:select{}, s:select{})
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
    end)
end

g.test_multikey_reserves_one_tuple = function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        local keys = {}
        -- Descending, repeated keys exercise sorting and compaction without
        -- changing the tuple shared by all entries in the in-memory tree.
        for i = 256, 1, -1 do
            table.insert(keys, i)
            table.insert(keys, i)
        end
        s:insert{1, keys, string.rep('x', 64 * 1024)}
        box.snapshot()
        s:create_index('sk', {
            unique = false, parts = {{2, 'unsigned', path = '[*]'}},
        })
        t.assert_equals(s.index.sk:count(), 256)
        for i = 1, 256 do
            t.assert_equals(s.index.sk:count{i}, 1)
        end
    end)
end

g.test_excluded_keys_need_no_quota = function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        local payload = string.rep('x', 600 * 1024)
        s:insert{1, {}, payload}
        box.snapshot()
        s:insert{2, {box.NULL, box.NULL}, payload}
        box.snapshot()
        s:create_index('sk', {parts = {
            {2, 'unsigned', path = '[*]', is_nullable = true,
             exclude_null = true},
        }})
        t.assert_equals(s.index.sk:select{}, {})
        t.assert_equals(s:count(), 2)
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
    end)
end

g.test_partial_multikey_rollback = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        local keys = {}
        for i = 64, 1, -1 do
            table.insert(keys, i)
            table.insert(keys, i)
        end
        s:insert{1, keys, string.rep('x', 64 * 1024)}
        box.snapshot()
        local opts = {unique = false,
                      parts = {{2, 'unsigned', path = '[*]'}}}
        box.error.injection.set('ERRINJ_VY_BUILD_INSERT_COUNTDOWN', 2)
        t.assert_error_covers({code = box.error.INJECTION},
                              s.create_index, s, 'sk', opts)
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
        box.error.injection.set('ERRINJ_VY_BUILD_INSERT_COUNTDOWN', -1)
        s:create_index('sk', opts)
        t.assert_equals(s.index.sk:count(), 64)
        box.snapshot()
        t.assert_equals(box.stat.vinyl().memory.level0, 0)
    end)
end

g.test_multikey_collation = function(cg)
    cg.server:exec(function()
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        s:insert{1, {'b', 'A', box.NULL, 'B', 'a'}}
        s:create_index('sk', {parts = {
            {2, 'string', path = '[*]', collation = 'unicode_ci',
             is_nullable = true, exclude_null = true},
        }})
        t.assert_equals(s.index.sk:count(), 2)
        t.assert_equals(s.index.sk:count{'A'}, 1)
        t.assert_equals(s.index.sk:count{'b'}, 1)
    end)
end

g.test_cancel_first_row_quota_wait = function(cg)
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        local other = box.schema.space.create('other', {engine = 'vinyl'})
        other:create_index('pk')
        local payload = string.rep('x', 600 * 1024)
        s:insert{1, 1, payload}
        box.snapshot()
        box.cfg{vinyl_timeout = 10}
        box.begin()
        other:insert{1, payload}
        local build = fiber.new(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        build:set_joinable(true)
        -- The other transaction's reservation cannot be reclaimed by a dump.
        t.helpers.retrying({}, function()
            t.assert_equals(box.stat.vinyl().regulator.blocked_writers, 1)
        end)
        build:cancel()
        t.assert_not(build:join(10))
        box.rollback()
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
        s:create_index('sk', {parts = {{2, 'unsigned'}}})
        t.assert_equals(s.index.sk:select{}, s:select{})
        t.assert_equals(box.stat.vinyl().regulator.blocked_writers, 0)
    end)
end

g.test_quota_error_is_not_hidden_by_restart = function(cg)
    t.tarantool.skip_if_not_debug()
    cg.server:exec(function()
        local fiber = require('fiber')
        local s = box.schema.space.create('test', {engine = 'vinyl'})
        s:create_index('pk')
        local other = box.schema.space.create('other', {engine = 'vinyl'})
        other:create_index('pk')
        local payload = string.rep('x', 600 * 1024)
        s:insert{1, 1, payload}
        box.snapshot()
        box.begin()
        other:insert{1, payload}
        box.cfg{vinyl_timeout = 0.001}
        local cursor_writes = 0
        local function on_cursor_replace(_, new)
            if new ~= nil and new[1] == s.id then
                cursor_writes = cursor_writes + 1
            end
        end
        box.space._index_local:on_replace(on_cursor_replace)
        box.error.injection.set('ERRINJ_VY_QUOTA_DELAY', true)
        local build = fiber.new(function()
            s:create_index('sk', {parts = {{2, 'unsigned'}}})
        end)
        build:set_joinable(true)
        t.helpers.retrying({}, function()
            t.assert_equals(box.stat.vinyl().regulator.blocked_writers, 1)
        end)
        box.error.injection.set('ERRINJ_VY_QUOTA_DELAY', false)
        -- Insert behind the batch cursor before the builder resumes.
        -- Prepare requests a restart, but the quota error must end the build.
        local writer = fiber.new(function() s:insert{0, 0} end)
        writer:set_joinable(true)
        t.assert(writer:join(10))
        local ok, err = build:join(10)
        box.space._index_local:on_replace(nil, on_cursor_replace)
        t.assert_not(ok)
        t.assert_equals(err.code, box.error.VY_QUOTA_TIMEOUT)
        -- A retry could commit the small new row before failing on row 1.
        t.assert_equals(cursor_writes, 0)
        box.rollback()
        t.assert_equals(s.index.sk, nil)
        t.assert_equals(box.space._index_local:get{s.id, 1}, nil)
    end)
end
