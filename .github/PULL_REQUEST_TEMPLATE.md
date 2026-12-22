## Summary

Briefly describe what this PR changes and why.

## Related Issues

Closes #

## Type of Change

- [ ] Bug fix
- [ ] New feature
- [ ] Refactor / architecture cleanup
- [ ] Packaging / CI / Release
- [ ] Documentation

## Verification

List the checks you ran locally:

- [ ] `go -C daemon vet ./... && go -C daemon test -race -count=1 ./...`
- [ ] `./app/bundle.sh && codesign --verify --deep --strict app/dist/AgyPet.app` (macOS)
- [ ] `node --check` on modified Web UI / Windows JS files
- [ ] `bash -n` on modified shell scripts / `python3 -m json.tool` on modified JSON manifests

## Checklist

- [ ] Changes stay focused and avoid unintended edits outside the PR scope
- [ ] No secrets, tokens, or heavy media assets were committed
- [ ] Relevant documentation / `CHANGELOG.md` updated if user-facing behavior changed
