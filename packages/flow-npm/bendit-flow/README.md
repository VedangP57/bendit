# bendit-flow

bendit-flow is an add-on to [bendit](https://github.com/VedangP57/bendit): it runs a coding
agent through a workflow, from ticket to pull request (design, plan, test-first build, review
and QA proof). It needs bendit, whose guards must be on in every session a run launches.

```
npm i -g bendit-flow
bendit-flow plugin install
bendit-flow doctor
```

npm installs the one `bendit-flow-<os>-<arch>` package that matches this machine (macOS or
Linux, arm64 or x64), and `bendit-flow` runs the binary from it. Installing with
`--no-optional` skips that package, and `bendit-flow` then says which one is missing.

The same binaries, with a `checksums.txt`, are on each release at
https://github.com/VedangP57/bendit/releases.
