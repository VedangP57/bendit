import { notifierHooks, samskaraHooks } from "@bendit-flow/core";
import * as sdk from "@bendit-flow/sdk";
import { plugin } from "bun";
import * as zod from "zod";

// A project's schemas, verifiers and hooks import these, often from a folder with no
// node_modules: the program answers with its own copies, so they share its one zod.
export const SERVED_MODULES: Readonly<Record<string, Record<string, unknown>>> = {
  "@bendit-flow/sdk": sdk,
  zod,
  "bendit-flow:notifier": notifierHooks,
  "bendit-flow:samskara": samskaraHooks,
};

export const serveModules = (): void => {
  plugin({
    name: "bendit-flow-served-modules",
    setup: (build) => {
      for (const [name, exports] of Object.entries(SERVED_MODULES)) {
        build.module(name, () => ({ exports, loader: "object" }));
      }
    },
  });
};
