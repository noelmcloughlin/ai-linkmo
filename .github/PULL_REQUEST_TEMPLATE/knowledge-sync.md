<!-- A sidecar sync. The lines above are the sync's report: the release, the files it changed and the pin. -->

## Reviewer checklist

- [ ] The diff changes only the sidecar's copies, the site's copies, the `ktl` pin and its lock, the schema link in `.lokf/README.md`, and the changelog.
- [ ] Where `.lokf/README.md` changes, its link to LOKF's schema names the commit tagged with the `lokf` floor, the last line that `git ls-remote https://github.com/nicholsn/lokf 'refs/tags/v<floor>' 'refs/tags/v<floor>^{}'` prints.
- [ ] Any workflow changes held above are read and applied on this branch.
