// Firstmate's home-persistent Pi transcript presentation toggle.
//
// The baseline is verified against Pi 0.81.1, 0.82.0, and 0.84.4, which expose built-in
// ToolDefinitions, per-slot renderers, renderShell: "self", session_start replacement
// reasons, agent_start and agent_settled, ExtensionUIContext.setToolsExpanded(),
// setWorkingVisible(), setWidget()
// with a disposable component factory, and setHiddenThinkingLabel().
// `config/calm-ship` selects whether ./lib/fm-calm-working-ship.ts or
// ./lib/fm-calm-working-spaceship.ts owns the animated working presentation this file
// installs. The focused tests pin those assumptions but never reject a
// newer Pi solely for its version. The collapsed-thinking, operational-user, and
// queued-operational presentation adapters probe the exact API they patch and degrade
// independently with a diagnostic (see installCalmPresentationAdapter below) if a future
// Pi removes it. Pi's renderer-only resolver and the named codemode adapter are verified
// on Pi 1.4.0, but that resolver is not a global transcript filter.
// docs/configuration.md owns the home-local Calm preference contract.
//
// Pi has one first-registration-wins ToolDefinition per tool name, with no merge or
// unregister operation. Keep Calm-off registration empty; keep Calm-on load-time
// registration synchronous because restored rows capture the registry before
// session_start; and collision-check only the later first-activation path, when
// getAllTools() is reliable. docs/calm-mode-feasibility.md owns the Pi-source evidence
// and docs/calm.md owns the user-facing behavior and non-retroactive first-toggle bound.
import { randomUUID } from "node:crypto";
import {
  mkdirSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type {
  ExtensionAPI,
  ExtensionUIContext,
  ToolDefinition,
  ToolInfo,
  ToolRenderResultOptions,
} from "@earendil-works/pi-coding-agent";
import {
  createBashToolDefinition,
  createEditToolDefinition,
  createFindToolDefinition,
  createGrepToolDefinition,
  createLsToolDefinition,
  createReadToolDefinition,
  createWriteToolDefinition,
} from "@earendil-works/pi-coding-agent";
import { Box, Container, getKeybindings, type Component, type TUI } from "@earendil-works/pi-tui";
import type { TSchema } from "typebox";
import { installCalmAssistantLayout } from "./lib/fm-calm-assistant-layout.ts";
import { installCalmOperationalUserLayout } from "./lib/fm-calm-operational-user-layout.ts";
import {
  installCalmPendingOperationalLayout,
  refreshCalmPendingOperationalRows,
} from "./lib/fm-calm-pending-operational-layout.ts";
import {
  CALM_WORKING_SHIP_WIDGET_KEY,
  createCalmWorkingShipAnimation,
  createCalmWorkingShipWidget,
  type CalmWorkingShipAnimation,
} from "./lib/fm-calm-working-ship.ts";
import {
  createCalmWorkingSpaceshipAnimation,
  createCalmWorkingSpaceshipWidget,
  type CalmWorkingSpaceshipAnimation,
} from "./lib/fm-calm-working-spaceship.ts";
import {
  calmPresentationHides,
  calmPresentationIsActive,
  FIRSTMATE_CALM_PRESENTATION_EVENT,
  registerFirstmateSyntheticPresentation,
  setCalmPresentation,
  setCalmStockExportRendering,
} from "./lib/fm-calm-visibility.ts";

type DefinitionFactory<TParams extends TSchema, TDetails, TState> = (
  cwd: string,
) => ToolDefinition<TParams, TDetails, TState>;

type RenderContext<TParams extends TSchema, TDetails, TState> = Parameters<
  NonNullable<ToolDefinition<TParams, TDetails, TState>["renderCall"]>
>[2];

type RenderArgs<TParams extends TSchema, TDetails, TState> = Parameters<
  NonNullable<ToolDefinition<TParams, TDetails, TState>["renderCall"]>
>[0];

type RenderTheme<TParams extends TSchema, TDetails, TState> = Parameters<
  NonNullable<ToolDefinition<TParams, TDetails, TState>["renderCall"]>
>[1];

type RenderResult<TParams extends TSchema, TDetails, TState> = Parameters<
  NonNullable<ToolDefinition<TParams, TDetails, TState>["renderResult"]>
>[0];

type StandardShellState = {
  shell?: Box;
  call?: Component;
  result?: Component;
};

const refreshCodemodeShell = (
  state: StandardShellState,
  theme: RenderTheme<any, any, any>,
  context: RenderContext<any, any, any>,
): Box => {
  const background = context.isPartial
    ? (text: string) => theme.bg("toolPendingBg", text)
    : context.isError
      ? (text: string) => theme.bg("toolErrorBg", text)
      : (text: string) => theme.bg("toolSuccessBg", text);
  const shell = state.shell ?? new Box(context.outputPad, 1, background);
  state.shell = shell;
  shell.setBgFn(background);
  shell.setPaddingX(context.outputPad);
  shell.clear();
  if (state.call) shell.addChild(state.call);
  if (state.result) shell.addChild(state.result);
  return shell;
};

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");

// Resolves symlinks before comparing tool-ownership identity below: sourceInfo.path
// values come from independent path-resolution code paths (this module's own
// import.meta.url vs. Pi's extension loader), and macOS alone symlinks /tmp and /var
// to /private/..., so lexical string comparison alone spuriously reads a symlinked
// self-path as a foreign one. Falls back to the raw path for synthetic, non-file
// sourceInfo paths such as "<builtin:read>" or "<inline>", which realpathSync rejects.
const realpathOrSelf = (path: string): string => {
  try {
    return realpathSync(path);
  } catch {
    return path;
  }
};
const extensionRealFile = realpathOrSelf(extensionFile);

// Each presentation adapter probes the exact Pi API it patches. If a future Pi removes
// that API, only the affected adapter degrades; the rest of Calm keeps working.
function installCalmPresentationAdapter(name: string, install: () => void): void {
  try {
    install();
  } catch (error) {
    const reason = error instanceof Error ? error.message : String(error);
    console.error(`Firstmate Calm: ${name} presentation adapter unavailable, skipping. ${reason}`);
  }
}

export default function (pi: ExtensionAPI) {
  if (process.env.FM_TASK_ID) return;
  installCalmPresentationAdapter("collapsed-thinking", installCalmAssistantLayout);
  installCalmPresentationAdapter("operational-user-row", installCalmOperationalUserLayout);
  installCalmPresentationAdapter("queued-operational-row", installCalmPendingOperationalLayout);

  let exportRendering = false;
  let removeTerminalInputHandler: (() => void) | undefined;
  // One logical agent run, tracked from agent_start through agent_settled rather than
  // from turns or tool calls, so the working presentation never flickers between tool
  // calls, automatic continuations, retries, or compaction that stay inside the same
  // run.
  let agentRunActive = false;
  let workingShown = false;
  let workingWidgetDisposed = false;

  const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
  const configDirectory = process.env.FM_CONFIG_OVERRIDE || resolve(fmHome, "config");
  const calmPreferencePath = resolve(configDirectory, "calm");
  // The selectable working-presentation variant, resolved from the same home and
  // FM_CONFIG_OVERRIDE rules as config/calm and re-read wherever that preference is
  // re-read. Anything other than "spaceship", including an absent file, keeps the
  // boat, which stays the default.
  const calmShipPath = resolve(configDirectory, "calm-ship");
  const loadCalmShipSelection = (): "boat" | "spaceship" => {
    let stored: string;
    try {
      stored = readFileSync(calmShipPath, "utf8").trim();
    } catch {
      return "boat";
    }
    return stored === "spaceship" ? "spaceship" : "boat";
  };

  type WorkingPresentation = {
    kind: "boat" | "spaceship";
    animation: CalmWorkingShipAnimation | CalmWorkingSpaceshipAnimation;
    createWidget(tui: TUI): Component & { dispose(): void };
    // Ambient presentations carry the run signal as their mode instead of their
    // visibility; the boat has no such mode because it exists only during a run.
    setWorking?: (working: boolean) => void;
  };
  // One working presentation and one animation instance per extension lifetime.
  // Hiding the working widget freezes this state; the next working period resumes it.
  // session_start resets it so a fresh Pi session starts at the normal initial pose.
  // Never module-global.
  const createWorkingPresentation = (kind: "boat" | "spaceship"): WorkingPresentation => {
    if (kind === "spaceship") {
      const animation = createCalmWorkingSpaceshipAnimation();
      return {
        kind,
        animation,
        createWidget: (tui) => createCalmWorkingSpaceshipWidget(tui, animation),
        setWorking: (active) => animation.setWorking(active),
      };
    }
    const animation = createCalmWorkingShipAnimation();
    return { kind, animation, createWidget: (tui) => createCalmWorkingShipWidget(tui, animation) };
  };
  let working = createWorkingPresentation(loadCalmShipSelection());

  // Removes the installed presentation and restores Pi's stock working row. A widget
  // another extension took over is left alone: its disposal is what recorded that.
  const clearWorkingPresentation = (ui: ExtensionUIContext): void => {
    if (!workingShown) return;
    if (!workingWidgetDisposed) ui.setWidget(CALM_WORKING_SHIP_WIDGET_KEY, undefined);
    workingShown = false;
    ui.setWorkingVisible(true);
  };

  // Single owner of Calm's working-row presentation choice, installing whichever
  // variant config/calm-ship selected under the one working-row slot shared with
  // standalone Pi Calm: the dispose signal prevents turning Firstmate Calm off from
  // clearing a widget that the other extension installed. The widget is only created
  // or removed on a real transition, so repeated starts cannot duplicate its timer.
  const applyWorkingPresentation = (
    ui: ExtensionUIContext,
    forceStockVisibility = false,
  ): void => {
    // Two lifetimes meet here. The boat is a working row: it exists only while one
    // logical agent run is under way. The spaceship is ambient: it is present the whole
    // time Calm is active, and the same run signal drives its mode instead of its
    // visibility. Either way Pi's stock working row is replaced only while one is shown.
    const showWorking =
      calmPresentationIsActive() && (working.kind === "spaceship" || agentRunActive);
    if (showWorking !== workingShown) {
      workingShown = showWorking;
      if (showWorking) {
        ui.setWidget(CALM_WORKING_SHIP_WIDGET_KEY, (tui) => {
          workingWidgetDisposed = false;
          const widget = working.createWidget(tui);
          const dispose = widget.dispose;
          widget.dispose = () => {
            workingWidgetDisposed = true;
            dispose();
          };
          return widget;
        });
        ui.setWorkingVisible(false);
      } else if (!workingWidgetDisposed) {
        ui.setWidget(CALM_WORKING_SHIP_WIDGET_KEY, undefined);
        ui.setWorkingVisible(true);
      }
    } else if (forceStockVisibility && !showWorking && !workingWidgetDisposed) {
      ui.setWorkingVisible(true);
    }
    // Warp while the run is thinking, drift back to the resting pose when it settles.
    if (showWorking) working.setWorking?.(agentRunActive);
  };
  // "max" is the legacy value written by the removed third presentation level, whose
  // behavior is now ordinary Calm; a home upgraded from it restores as on rather than
  // dropping to off. docs/configuration.md owns the persisted value schema.
  const loadCalmPreference = (): boolean => {
    let stored: string;
    try {
      stored = readFileSync(calmPreferencePath, "utf8").trim();
    } catch {
      return false;
    }
    return stored === "on" || stored === "max";
  };
  const persistCalmPreference = (active: boolean): void => {
    mkdirSync(dirname(calmPreferencePath), { recursive: true });
    const temporaryPath = `${calmPreferencePath}.${process.pid}.${randomUUID()}.tmp`;
    try {
      writeFileSync(temporaryPath, active ? "on\n" : "off\n", {
        encoding: "utf8",
        flag: "wx",
        mode: 0o600,
      });
      renameSync(temporaryPath, calmPreferencePath);
    } finally {
      rmSync(temporaryPath, { force: true });
    }
  };

  const publishPresentationState = (): void => {
    pi.events.emit(FIRSTMATE_CALM_PRESENTATION_EVENT, {
      active: calmPresentationIsActive(),
      stockExportRendering: exportRendering,
    });
  };

  registerFirstmateSyntheticPresentation(pi);

  // Every on-screen tool row Calm currently presents, keyed by the row-local state Pi
  // hands its render slots, so Calm can repaint exactly those rows without touching
  // Pi's transcript. Pi can re-render a row at any time - the built-in edit row
  // invalidates itself once its diff is ready - so a row can be redrawn during the
  // window where /export forces stock rendering and keep that stock content
  // afterwards. Rows Pi's exporter renders are excluded: those use throwaway state
  // and never appear on screen. Cleared per session lifetime, which rebuilds the rows.
  const calmToolRowRepaints = new Map<object, () => void>();
  const rememberCalmToolRow = (state: object, invalidate: unknown): void => {
    if (exportRendering || typeof invalidate !== "function") return;
    calmToolRowRepaints.set(state, invalidate as () => void);
  };
  const repaintCalmToolRows = (): void => {
    for (const invalidate of calmToolRowRepaints.values()) invalidate();
  };

  // Codemode is a Pi extension tool rather than one of Calm's registered tools.
  // Use Pi's renderer-only resolver so its execution and result data stay untouched.
  // Self-rendering hides the whole row; Calm-off uses Pi's default padded shell around
  // the original components, and stock export rendering delegates directly to Pi.
  installCalmPresentationAdapter("codemode-tool-row", () => {
    if (typeof pi.registerToolRenderer !== "function") {
      throw new Error("ExtensionAPI.registerToolRenderer is unavailable");
    }
    pi.registerToolRenderer((toolName, next) => {
      if (toolName !== "codemode") return next();

      const original = next();
      const shells = new WeakMap<object, StandardShellState>();
      const shellFor = (context: RenderContext<any, any, any>): StandardShellState => {
        const rowState = context.state as object;
        rememberCalmToolRow(rowState, context.invalidate);
        let state = shells.get(rowState);
        if (!state) {
          state = {};
          shells.set(rowState, state);
        }
        return state;
      };
      return {
        renderShell: "self",
        renderCall(args, theme, context) {
          const state = shellFor(context);
          const call = original?.renderCall?.(args, theme, {
            ...context,
            lastComponent: state.call,
          });
          if (exportRendering) return call ?? new Container();
          state.call = call;
          if (calmPresentationHides("assistant-tool-call")) return new Container();
          return refreshCodemodeShell(state, theme, context);
        },
        renderResult(result, options, theme, context) {
          const state = shellFor(context);
          const renderedResult = original?.renderResult?.(result, options, theme, {
            ...context,
            lastComponent: state.result,
          });
          if (exportRendering) return renderedResult ?? new Container();
          state.result = renderedResult;
          if (calmPresentationHides("tool-result")) return new Container();
          refreshCodemodeShell(state, theme, context);
          return new Container();
        },
      };
    });
  });

  function wrapBuiltIn<TParams extends TSchema, TDetails, TState>(
    factory: DefinitionFactory<TParams, TDetails, TState>,
  ): ToolDefinition<TParams, TDetails, TState> {
    const definitions = new Map<string, ToolDefinition<TParams, TDetails, TState>>();
    const definitionFor = (cwd: string): ToolDefinition<TParams, TDetails, TState> => {
      let definition = definitions.get(cwd);
      if (!definition) {
        definition = factory(cwd);
        definitions.set(cwd, definition);
      }
      return definition;
    };

    const original = definitionFor(process.cwd());
    const originalRenderCall = original.renderCall;
    const originalRenderResult = original.renderResult;
    const originalSelfShell = original.renderShell === "self";
    const standardShells = new WeakMap<object, StandardShellState>();

    if (!originalRenderCall || !originalRenderResult) {
      throw new Error(`Firstmate calm mode requires both render slots for Pi built-in tool ${original.name}`);
    }

    const shellStateFor = (
      context: RenderContext<TParams, TDetails, TState>,
    ): StandardShellState => {
      const rowState = context.state as object;
      let shellState = standardShells.get(rowState);
      if (!shellState) {
        shellState = {};
        standardShells.set(rowState, shellState);
      }
      return shellState;
    };

    const refreshStandardShell = (
      state: StandardShellState,
      theme: RenderTheme<TParams, TDetails, TState>,
      context: RenderContext<TParams, TDetails, TState>,
    ): Box => {
      const background = context.isPartial
        ? (text: string) => theme.bg("toolPendingBg", text)
        : context.isError
          ? (text: string) => theme.bg("toolErrorBg", text)
          : (text: string) => theme.bg("toolSuccessBg", text);
      const shell = state.shell ?? new Box(1, 1, background);
      state.shell = shell;
      shell.setBgFn(background);
      shell.clear();
      if (state.call) shell.addChild(state.call);
      if (state.result) shell.addChild(state.result);
      return shell;
    };

    return {
      ...original,
      renderShell: "self",

      async execute(toolCallId, params, signal, onUpdate, ctx) {
        return definitionFor(ctx.cwd).execute(toolCallId, params, signal, onUpdate, ctx);
      },

      renderCall(
        args: RenderArgs<TParams, TDetails, TState>,
        theme: RenderTheme<TParams, TDetails, TState>,
        context: RenderContext<TParams, TDetails, TState>,
      ) {
        rememberCalmToolRow(context.state as object, context.invalidate);
        if (exportRendering) return originalRenderCall(args, theme, context);
        if (calmPresentationHides("assistant-tool-call")) return new Container();
        if (originalSelfShell) return originalRenderCall(args, theme, context);

        const state = shellStateFor(context);
        state.call = originalRenderCall(args, theme, {
          ...context,
          lastComponent: state.call,
        });
        return refreshStandardShell(state, theme, context);
      },

      renderResult(
        result: RenderResult<TParams, TDetails, TState>,
        options: ToolRenderResultOptions,
        theme: RenderTheme<TParams, TDetails, TState>,
        context: RenderContext<TParams, TDetails, TState>,
      ) {
        rememberCalmToolRow(context.state as object, context.invalidate);
        if (exportRendering) return originalRenderResult(result, options, theme, context);
        if (calmPresentationHides("tool-result")) return new Container();
        if (originalSelfShell) return originalRenderResult(result, options, theme, context);

        const state = shellStateFor(context);
        state.result = originalRenderResult(result, options, theme, {
          ...context,
          lastComponent: state.result,
        });
        refreshStandardShell(state, theme, context);
        return new Container();
      },
    };
  }

  // Each wrapBuiltIn() call below has its own concrete TParams/TDetails/TState; the
  // array holding all seven has no single sound instantiation, so it is typed the same
  // way Pi's own ToolDefinition consumers erase this (any, any, any).
  const wrappedBuiltIns: ToolDefinition<any, any, any>[] = [
    wrapBuiltIn(createReadToolDefinition),
    wrapBuiltIn(createBashToolDefinition),
    wrapBuiltIn(createEditToolDefinition),
    wrapBuiltIn(createWriteToolDefinition),
    wrapBuiltIn(createGrepToolDefinition),
    wrapBuiltIn(createFindToolDefinition),
    wrapBuiltIn(createLsToolDefinition),
  ];

  // True once this extension has handled built-in registration for its lifetime:
  // either all seven synchronously at load, or only the uncontested subset during
  // first activation.
  let builtInsRegistered = false;

  // Gate on Calm already being on at load time. This must stay synchronous and
  // unconditional here (see file header): a foreign-claim check is not reachable at
  // this point, while deferral would make restored rows capture the wrong definition.
  // A Calm-off session or reload registers nothing and creates no collision exposure.
  if (loadCalmPreference()) {
    for (const tool of wrappedBuiltIns) pi.registerTool(tool);
    builtInsRegistered = true;
  }

  // Which of the 7 built-ins are currently owned by a different, non-builtin
  // extension. Only safe to call once every extension has finished loading (see file
  // header); never call this during the factory's own synchronous execution above.
  function contestedBuiltIns(): ToolDefinition<any, any, any>[] {
    let registered: ToolInfo[];
    try {
      registered = pi.getAllTools();
    } catch (error) {
      const reason = error instanceof Error ? error.message : String(error);
      console.error(`Firstmate Calm: built-in ownership check unavailable, claiming every built-in unconditionally. ${reason}`);
      return [];
    }
    return wrappedBuiltIns.filter((tool) => {
      const owner = registered.find((info) => info.name === tool.name)?.sourceInfo;
      return owner !== undefined && owner.source !== "builtin" && realpathOrSelf(owner.path) !== extensionRealFile;
    });
  }

  // The first time Calm turns on in a session that started off, claim every
  // uncontested built-in and leave each contested tool and its owning extension
  // untouched. Tell the user which built-in Calm could not take over, since Calm's
  // presentation does not apply to it.
  function activateBuiltInsIfNeeded(ui: ExtensionUIContext): void {
    if (builtInsRegistered) return;
    const contested = contestedBuiltIns();
    const contestedNames = new Set(contested.map((tool) => tool.name));
    for (const tool of wrappedBuiltIns) {
      if (!contestedNames.has(tool.name)) pi.registerTool(tool);
    }
    builtInsRegistered = true;
    if (contested.length === 0) return;
    const names = contested.map((tool) => `"${tool.name}"`).join(", ");
    const plural = contested.length > 1;
    ui.notify(
      `Firstmate Calm: the ${names} built-in tool${plural ? "s are" : " is"} already provided by another extension, so Calm may not fully function for ${plural ? "them" : "it"} this session.`,
      "warning",
    );
    for (const tool of contested) {
      console.error(`Firstmate Calm: skipped claiming built-in "${tool.name}" because another extension already owns it.`);
    }
  }

  // Backstop for the one case activateBuiltInsIfNeeded cannot reach: Calm registered
  // unconditionally at load time because it was already on, without any chance to
  // check for a foreign claim first, so it can still silently lose a name to an
  // earlier-loaded extension. Runs on every session_start reason because a reload
  // rebuilds every extension's registrations from scratch, so last session's clean
  // bill of health does not carry over.
  function reportBuiltInLosses(): void {
    if (!builtInsRegistered) return;
    let registered: ToolInfo[];
    try {
      registered = pi.getAllTools();
    } catch (error) {
      const reason = error instanceof Error ? error.message : String(error);
      console.error(`Firstmate Calm: built-in ownership check unavailable. ${reason}`);
      return;
    }
    for (const tool of wrappedBuiltIns) {
      const owner = registered.find((info) => info.name === tool.name)?.sourceInfo;
      if (owner && owner.source !== "builtin" && realpathOrSelf(owner.path) !== extensionRealFile) {
        console.error(
          `Firstmate Calm: another extension (${owner.path}) also claimed the built-in "${tool.name}" tool and won; Calm's presentation for it is unavailable this session.`,
        );
      }
    }
  }

  pi.on("session_start", (_event, ctx) => {
    reportBuiltInLosses();
    calmToolRowRepaints.clear();
    exportRendering = false;
    setCalmPresentation(loadCalmPreference());
    setCalmStockExportRendering(false);
    publishPresentationState();
    agentRunActive = false;
    // A genuine new session lifetime starts the working presentation at its normal
    // initial pose, and re-reads which variant config/calm-ship selects. The previous
    // session's presentation is cleared first, so an ambient spaceship that outlived it
    // cannot be left orphaned when the new session starts with Calm off or a different
    // variant selected.
    clearWorkingPresentation(ctx.ui);
    const selectedKind = loadCalmShipSelection();
    if (selectedKind !== working.kind) working = createWorkingPresentation(selectedKind);
    working.animation.reset();
    workingShown = false;
    applyWorkingPresentation(ctx.ui, true);
    ctx.ui.setHiddenThinkingLabel(calmPresentationIsActive() ? "" : undefined);
    ctx.ui.setStatus("firstmate-calm", undefined);
    removeTerminalInputHandler?.();
    removeTerminalInputHandler = ctx.ui.onTerminalInput((data) => {
      if (!getKeybindings().matches(data, "tui.input.submit")) return undefined;

      const input = ctx.ui.getEditorText().trim();
      if (
        input !== "/share" &&
        input !== "/export" &&
        !input.startsWith("/export ")
      ) {
        return undefined;
      }

      exportRendering = true;
      setCalmStockExportRendering(true);
      publishPresentationState();
      setTimeout(() => {
        exportRendering = false;
        setCalmStockExportRendering(false);
        publishPresentationState();
        // Repaint the rows Calm presents, never the whole transcript. Pi's export
        // prints "Session exported to: <path>" immediately before this runs, and
        // since Pi 0.83.0 setToolsExpanded() emits its own status line; consecutive
        // status lines coalesce, so a tools-expanded round-trip here silently
        // overwrote the confirmation and left the captain no record of where their
        // export landed. Invalidating the rows individually repaints the same
        // content with no status line of its own, and setStatus adds the redraw the
        // rows that consult Calm live in render(), such as operational user rows,
        // need without appending anything to the transcript.
        repaintCalmToolRows();
        ctx.ui.setStatus("firstmate-calm", undefined);
      }, 0);
      return undefined;
    });
  });

  pi.on("agent_start", (_event, ctx) => {
    agentRunActive = true;
    applyWorkingPresentation(ctx.ui);
  });

  // agent_settled is emitted from a finally block, so it also covers abort and failure.
  pi.on("agent_settled", (_event, ctx) => {
    agentRunActive = false;
    applyWorkingPresentation(ctx.ui);
  });

  pi.on("session_shutdown", (_event, ctx) => {
    agentRunActive = false;
    // An ambient spaceship belongs to the session, so shutdown ends it outright; the
    // boat's own apply already removes it because its run has ended.
    if (working.kind === "spaceship") {
      clearWorkingPresentation(ctx.ui);
      return;
    }
    applyWorkingPresentation(ctx.ui);
  });

  pi.registerCommand("calm", {
    description: "Toggle Firstmate's supported conversation-only transcript presentation.",
    handler: async (_args, ctx) => {
      const active = !calmPresentationIsActive();
      persistCalmPreference(active);
      setCalmPresentation(active);
      if (active) activateBuiltInsIfNeeded(ctx.ui);
      publishPresentationState();
      applyWorkingPresentation(ctx.ui, true);
      // Pi re-runs every assistant row's layout from this call even when the label is
      // unchanged, which is what makes a toggle apply to rows already on screen.
      ctx.ui.setHiddenThinkingLabel(active ? "" : undefined);
      ctx.ui.setStatus("firstmate-calm", undefined);
      refreshCalmPendingOperationalRows();

      const expanded = ctx.ui.getToolsExpanded();
      ctx.ui.setToolsExpanded(!expanded);
      ctx.ui.setToolsExpanded(expanded);
    },
  });
}
