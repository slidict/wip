# AGENTS.md

## Commit messages

This project uses [Conventional Commits](https://www.conventionalcommits.org/).

Format: `<type>[optional scope]: <description>`

Common types: `feat`, `fix`, `docs`, `style`, `refactor`, `test`, `chore`, `ci`.

Use `!` (for example, `feat!:`) or a `BREAKING CHANGE:` footer only for changes that
break existing users of the configuration, CLI, or documented behaviour. Internal
refactors and tests do not qualify. A `!` in a pull request title or direct commit on `main`,
or a breaking footer in a direct commit, makes the next automatic bump major.

Examples:

- `feat(cli): add doctor command`
- `fix(config): accept positional path argument`
- `ci: add push trigger for main`
