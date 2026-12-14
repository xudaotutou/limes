Two readings of the same run: the bounds the host sets (which limit what the agent may
spend, not how it should work) and the meter it keeps (what the run has actually spent,
as the provider reported it). Merged from the former `config` and `meter` interfaces:
a bound and the spend against it are read together, and one import is one thing for the
guest to consult. The record types keep their fields and meaning but take a `-snapshot`
suffix, because WIT has a single name space per interface: a `settings` function and a
`settings` record cannot coexist, so the accessors keep the plan's `settings()`/`usage()`
names and the records become `settings-snapshot`/`usage-snapshot`. The guest sees
`SettingsSnapshot`/`UsageSnapshot` (and `Harness`, unchanged) in its bindings.