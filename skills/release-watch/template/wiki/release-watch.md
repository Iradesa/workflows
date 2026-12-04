# release-watch

`standard-release-watch` polls the GitHub feeds listed in `release-watches.yml` every 15 minutes and starts each watch's handler DAG once per new matching release or tag. Trowel routes webhook-sourced watches through `/etc/trowel/conf.d/50-release-watch.yml`, which each run updates.

- Shared parts and how to add a watch: `/workflows/main/skills/release-watch/SKILL.md`
- State: `~/.local/state/release-watch/<watch>.json` (what each watch has seen and delivered)
- Check the watch list: `release-watch check`
- What would run now: `release-watch poll --dry-run`
- Run a handler again: `release-watch replay <watch> <tag>`

## Watches

| Watch | Repository | Handler | Why |
| --- | --- | --- | --- |
