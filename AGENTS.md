# Local checks

Run `dart analyze` on changed code and target the relevant `dart test` file. Include
`dart test test/reliability_test.dart` for retry or recovery changes. Keep `.dart_tool`
and the pub cache by default. Use small local fixtures and remove temporary downloads
in teardown. Keep all CI and release checks intact.
