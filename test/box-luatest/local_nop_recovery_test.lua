local t = require('luatest')
local server = require('luatest.server')

local g = t.group('local_nop_recovery', {
    {force_recovery = false}, {force_recovery = true},
})

g.before_each(function(cg)
    cg.server = server:new({box_cfg = {memtx_use_mvcc_engine = true}})
    cg.server:start()
end)

g.after_each(function(cg)
    cg.server:drop()
end)

local function prepare_pending_transactions(cg, with_nop)
    cg.server:exec(function(with_nop)
        box.ctl.promote()
        local s = box.schema.space.create('sync', {is_sync = true})
        s:create_index('pk')
        local l = box.schema.space.create('local', {is_local = true})
        l:create_index('pk')
        l:insert{1}
        l:before_replace(function(old, new)
            if new[1] == 1 then return old end
            return new
        end)
        box.snapshot()
        require('compat').replication_synchro_timeout = 'new'
        box.cfg{
            replication_synchro_quorum = 2,
            replication_synchro_timeout = 1000,
            txn_synchro_timeout = 0.01,
        }
        t.assert_error_covers({code = box.error.SYNC_TIMEOUT}, s.insert, s, {1})
        box.begin()
        if with_nop then l:replace{1, 'ignored'} end
        l:replace{2}
        t.assert_error_covers({code = box.error.SYNC_TIMEOUT}, box.commit)
        t.assert_equals(box.info.synchro.queue.len, 2)
        t.assert_gt(box.info.vclock[box.info.id], box.info.vclock[0])
    end, {with_nop})
    cg.server.process:kill('KILL')
end

g.test_local_nop_in_pending_transaction = function(cg)
    prepare_pending_transactions(cg, true)
    cg.server:restart({box_cfg = {
        memtx_use_mvcc_engine = true,
        force_recovery = cg.params.force_recovery,
        replication_synchro_quorum = 2,
        replication_synchro_timeout = 1000,
    }})
    cg.server:exec(function()
        -- The local NOP must not acknowledge the global synchronous LSN.
        t.assert_equals(box.info.synchro.queue.len, 2)
        local tuples = box.atomic({txn_isolation = 'read-committed'}, function()
            return {box.space.sync:select{}, box.space['local']:select{}}
        end)
        t.assert_equals(tuples, {{{1}}, {{1}, {2}}})
        box.cfg{replication_synchro_quorum = 1}
        local promote = require('fiber').new(box.ctl.promote)
        promote:set_joinable(true)
        local ok, err = promote:join(10)
        t.assert(ok, tostring(err))
        t.helpers.retrying({}, function()
            t.assert_equals(box.info.synchro.queue.len, 0)
        end)
        t.assert_equals(box.space.sync:select{}, {{1}})
        t.assert_equals(box.space['local']:select{}, {{1}, {2}})
    end)
end

g.test_recovered_nop_does_not_wait_for_confirmation = function(cg)
    prepare_pending_transactions(cg, false)
    local before_cfg = [[
        require('compat').box_recovery_triggers_deprecation = 'old'
        require('trigger').set('box.space.local.before_recovery_replace',
            'skip_local_row', function(old, new)
                if new[1] == 2 then
                    rawset(_G, 'local_row_skipped', true)
                    return old
                end
                return new
            end)
    ]]
    cg.server:restart({
        box_cfg = {
            memtx_use_mvcc_engine = true,
            force_recovery = cg.params.force_recovery,
            replication_synchro_quorum = 2,
            replication_synchro_timeout = 1000,
        },
        env = {TARANTOOL_RUN_BEFORE_BOX_CFG = before_cfg},
    })
    cg.server:exec(function()
        t.assert_equals(_G.local_row_skipped, true)
        -- All rows of the local transaction became NOPs during recovery.
        -- Keeping it in limbo would give the queue a local LSN as its tail.
        t.assert_equals(box.info.synchro.queue.len, 1)
        box.cfg{replication_synchro_quorum = 1}
        box.ctl.promote()
        t.helpers.retrying({}, function()
            t.assert_equals(box.info.synchro.queue.len, 0)
        end)
        t.assert_equals(box.space.sync:select{}, {{1}})
        t.assert_equals(box.space['local']:select{}, {{1}})
    end)
end
