# Fixtures

`scheduleLeagueV2_fixture.json` is a SYNTHETIC schedule in the documented
NBA CDN schema (copied from airball's test fixture, 2026-12-12). Game ids,
dates and scores are invented for contract testing. It is not real
schedule data and must never be served as such outside tests
(`AIRBALL_API_FIXTURE` env var, test/CI only).
