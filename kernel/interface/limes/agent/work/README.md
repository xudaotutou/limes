The five capabilities a component cannot give itself, injected as typed imports.
The guest decides when and how to use them; the host only makes them possible.

This is a pure regrouping of the former seven imports, not a change of behaviour:
`executor` and `tasks` became `work` (both are the host running something on the guest's
behalf, and one lifecycle keeps foreground commands and background work from drifting
apart), and `config` and `meter` became `state` (the operator's bounds and the run's
actual spend are two readings of the same thing). Every `work`/`memory`/`control`/`llm`
method and every record, variant and field keeps its name and meaning; the two state
accessors are the deliberate rename
(`config.current` -> `state.settings`, `meter.current` -> `state.usage`), and the two
state records take a `-snapshot` suffix, because one interface cannot hold two names.
The package version is 0.2.0 because the
interface names a component links against changed: a component built for 0.1.0 cannot be
loaded by a 0.2.0 host, and every prebuilt harness must be rebuilt against this world.
Work the host does for the guest: a command in the foreground of a turn, or background
work the guest starts and then follows up on. Merged from the former `executor` and
`tasks` interfaces — the two halves keep their semantics, method names and field names,
because foreground execution and background execution differ only in when the guest wants
the answer.