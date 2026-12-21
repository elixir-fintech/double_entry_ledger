@wip @committed_ledger
Feature: Concurrency control
  Several clients can write to the same accounts at once. Each writer
  locks the accounts it touches before it reads their balances, so
  writers wait for each other instead of overwriting each other. Version
  and status checks behind the locks catch a writer that read too early,
  and it retries on fresh data.

  Background:
    Given a ledger instance
    And an asset account "cash:eur" in EUR
    And an equity account "capital:eur" in EUR

  Scenario: Concurrent transactions on one account both apply
    Given another client has created a posted transaction of 10000 EUR between "cash:eur" and "capital:eur" without committing it
    When I start creating a posted transaction of 5000 EUR between "cash:eur" and "capital:eur"
    Then my request waits for the other client
    When the other client commits
    Then my transaction is accepted
    And the posted balance of "cash:eur" is 15000
    And the posted balance of "capital:eur" is 15000
    And no "occ retry" telemetry event was emitted

  Scenario: Each transaction advances the account's lock version
    When I create a posted transaction of 10000 EUR between "cash:eur" and "capital:eur"
    Then the account "cash:eur" has lock version 2
    When I create a posted transaction of 5000 EUR between "cash:eur" and "capital:eur"
    Then the account "cash:eur" has lock version 3

  Scenario: A batch that read an account too early retries on the new balance
    Given I enqueue a create transaction command from "billing" with idempotency key "pay-1" with entries:
      | account     | amount | currency |
      | cash:eur    | 5000   | EUR      |
      | capital:eur | 5000   | EUR      |
    And another client has created a posted transaction of 10000 EUR between "cash:eur" and "capital:eur" without committing it
    When a batch starts processing the command
    Then the batch waits for the other client
    When the other client commits
    Then the command's queue item status is processed
    And the batch was retried 1 time
    And the posted balance of "cash:eur" is 15000

  Scenario: A hold posted by two clients at once is posted once
    The second client read the hold while it was still pending. Once it
    has the account locks it reads the status again and finds the hold
    already posted, so it is refused without a retry.
    Given I create a pending transaction of 20000 EUR between "cash:eur" and "capital:eur"
    And another client has posted the pending transaction without committing it
    When I start posting the pending transaction
    Then my request waits for the other client
    When the other client commits
    Then the update is rejected with an error containing "cannot update when in :posted state"
    And no "occ retry" telemetry event was emitted
    And the posted balance of "cash:eur" is 20000
    And the pending balance of "cash:eur" is 0

  Scenario: The same transaction sent by two clients at once is created once
    Given another client has created a posted transaction of 10000 EUR between "cash:eur" and "capital:eur" without committing it
    When I start creating the same transaction
    Then my request waits for the other client
    When the other client commits
    Then the transaction is rejected with an error containing "idempotency violation"
    And the posted balance of "cash:eur" is 10000

  Scenario: With serialized enqueue, queue positions follow commit order
    Without it, positions come from a sequence, and two concurrent
    enqueues can commit in the opposite order to their positions.
    Given serialized enqueue is enabled
    And another client has enqueued a command without committing it
    When I start enqueuing a command
    Then my request waits for the other client
    When the other client commits
    Then the other client's command has the lower queue position
