#!/usr/bin/env node
// npm's bin for bendit-flow-remote: the bendit-flow launcher, with "--remote" in front of the arguments.
process.argv.splice(2, 0, "--remote");
require("./bendit-flow.js");
