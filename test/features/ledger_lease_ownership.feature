Feature: Ledger lease ownership
  Each ledger has one lease row in PostgreSQL. The lease owner is the
  only writer allowed to claim or complete that ledger's queued
  commands: every queue write takes the lease row lock, proves its
  owner id and fencing token still hold, and refreshes the expiry. A
  dead owner's lease expires and is taken over, and the takeover
  reschedules whatever the dead owner left in flight.

  Background:
    Given a ledger instance
    And an asset account "cash:eur" in EUR
    And an equity account "capital:eur" in EUR

  Scenario: Acquiring a ledger lease
    When a node acquires the ledger lease
    Then the lease is granted
    And a "lease acquired" telemetry event is emitted

  Scenario: Only one node works a ledger at a time
    When a node acquires the ledger lease
    And another node tries to acquire the same lease
    Then the second node does not get the lease
    And the first node still holds the lease

  Scenario: A released lease can be acquired again
    When a node acquires the ledger lease
    And the node releases the lease
    And another node acquires the ledger lease
    Then the lease is granted
    And the fencing token was incremented

  Scenario: An expired lease is taken over by another node
    When a node acquires the ledger lease
    And the lease expires without being released
    And another node acquires the ledger lease
    Then the lease is granted
    And the fencing token was incremented
    And a "lease acquired" telemetry event is emitted with takeover true

  Scenario: Commands left processing by a dead owner are rescheduled
    Given I enqueue 1 create transaction commands from "billing"
    And the command was claimed by a node whose lease has since expired
    When another node acquires the ledger lease
    Then the command's queue item status is failed
    And the command is due for retry at once
    And a "command recovered" telemetry event is emitted with reason "takeover"

  Scenario: A stale owner cannot overwrite its successor
    Given I enqueue 1 create transaction commands from "billing"
    And the command was claimed by a node whose lease another node has taken over
    When the first node tries to complete the command
    Then the write is refused because the lease is lost
    And the command's queue item is unchanged
    And the ledger instance has 0 transactions
    When the new owner processes the command
    Then the command's queue item status is processed
    And the posted balance of "cash:eur" is 10000

  Scenario: A processor that loses its lease mid-command stops without writing
    Given I enqueue 2 create transaction commands from "billing"
    And a processor has claimed the first command
    And another node has taken over the lease
    When the processor tries to complete the command
    Then a "lease lost" telemetry event is emitted with source "transaction"
    And the processor stops
    And the ledger instance has 0 transactions
    And the second command is still pending

  Scenario: A drained ledger releases its lease
    Given I enqueue 1 create transaction commands from "billing"
    When the command queue processes the ledger's commands
    Then the command's queue item status is processed
    And the lease is released with reason "drained"

  @committed_ledger
  Scenario: Lease contention is reported rather than blocking
    A node taking over an expired lease waits for its row lock only up
    to the configured lock timeout, then reports contention.
    Given an expired lease whose row another connection has locked
    When a node tries to acquire the lease
    Then the acquisition reports contention

  Scenario: The lease covers queued commands only
    Synchronous processing takes no lease: it runs on the calling node
    and is serialized against the queue owner only by the account locks.
    Given a node holds the ledger lease
    When I create a posted transaction of 100000 EUR between "cash:eur" and "capital:eur"
    Then the posted balance of "cash:eur" is 100000
    And the ledger lease is unchanged

  Scenario: Claiming a command extends the lease
    Queue writes push the expiry forward, so a long drain is not
    mistaken for a dead owner.
    Given I enqueue 1 create transaction commands from "billing"
    And a node holds the ledger lease
    When the node claims the command
    Then the lease expiry has moved forward
    And no "lease renewed" telemetry event was emitted

  Scenario: A processor between two commands renews its lease
    Given I enqueue 2 create transaction commands from "billing"
    And a processor is between the two commands
    When its lease renewal comes due
    Then a "lease renewed" telemetry event is emitted
    And the lease expiry has moved forward
    And the fencing token is unchanged

  Scenario: A processor that finds its lease lost at renewal stops
    Given I enqueue 2 create transaction commands from "billing"
    And a processor is between the two commands
    And another node has taken over the lease
    When its lease renewal comes due
    Then a "lease lost" telemetry event is emitted with source "renewal"
    And the processor stops
    And the second command is still pending

  @committed_ledger
  Scenario: A worker that finds the lease row busy hands its claim back
    The worker could not take the lease row lock in time, so nothing was
    written. The command returns to the queue under the same lease.
    Given I enqueue 1 create transaction commands from "billing"
    And a processor has claimed the first command
    And another connection has locked the lease row
    When the processor tries to complete the command
    Then the command is not completed while the row is locked
    When the lease row lock is released
    Then the command is claimed a second time
    And the command's queue item status is processed
    And the command was retried 0 times
