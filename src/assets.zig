//! Files embedded in the binary and written out by `ztask init` / `ztask install-skill`.
//! The sources live in scraper/ and skills/ (wired up as anonymous imports in build.zig).
pub const scraper_ts = @embedFile("scraper_ts");
pub const scraper_package_json = @embedFile("scraper_package_json");
pub const scraper_tsconfig = @embedFile("scraper_tsconfig");
/// Default scraper layout (selectors + board fields); profiles can merge their own file over it.
pub const scraper_layout = @embedFile("scraper_layout");
pub const skill_md = @embedFile("skill_md");

pub const ztask_gitignore =
    \\# machine-local, never commit
    \\browser-profile/
    \\scripts/node_modules/
    \\snapshots/
    \\run/
    \\*.tmp
    \\
;

pub const ztask_readme =
    \\# .ztask
    \\
    \\Local, git-friendly task tracking for your Monday.com items, managed by `ztask`.
    \\
    \\- `config.json`  accounts / teams / profiles: edit with `ztask account|team|profile|config`
    \\- `state.json`   current task and last sync time
    \\- `tasks/*.json` one file per task (optionally linked to a Monday item)
    \\- `log.jsonl`    append-only progress log (one JSON event per line)
    \\- `schedules/`   scheduled jobs (`ztask schedule`); `run/` holds this machine's tick state
    \\- `checkpoints/` handoffs between agents (`ztask checkpoint`, `ztask resume`)
    \\- `scripts/`     Playwright scraper used by `ztask scrape` (read-only)
    \\
    \\Commit this folder to keep your progress history in git.
    \\
;
