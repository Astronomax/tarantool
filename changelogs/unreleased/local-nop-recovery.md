## bugfix/core

* Fixed recovery of local transactions containing NOP rows while synchronous
  transactions are waiting for confirmation. A local NOP no longer acknowledges
  a global LSN, and a transaction whose rows all become NOPs during recovery
  does not wait for confirmation.
