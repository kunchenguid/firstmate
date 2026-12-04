// Firstmate's Calm-only animated spaceship working presentation.
//
// This module is the selectable spaceship counterpart of fm-calm-working-ship.ts and
// follows the same contract shape the redesigned `.pi/extensions/fm-calm.ts` consumes:
// a caller-owned animation, a temporary TUI widget bound to it, and the one working-row
// slot shared with the boat and standalone Pi Calm. Unlike the boat, which exists only
// while one logical agent run is under way, this presentation is ambient: while Calm is
// active and config/calm-ship selects it, the banner is present for the whole session
// and drifts while idle.
// `.pi/extensions/fm-calm.ts` owns when either presentation is installed and removed,
// drives setWorking() from the same run-visibility signals the boat consumes so a run
// is what puts the banner into warp, and stays the sole caller of setWorkingVisible().
// docs/calm.md owns the captain-facing contract.
//
// Two modes and one bounded transition:
//
// - IDLE: the rest mode the settle transition below returns to; the saucer drifts
//   slowly and continuously left to right across the banner in the two-row rest pose
//   (the three-cell `(|)` saucer over the three-cell `|^|` hull, centered), one column
//   every IDLE_TICKS_PER_MOVE ticks (~1.5 seconds), wrapping marquee-style back to the
//   left edge when it crosses the right edge, while the hull row's asymmetric `*`/`.`
//   starfield streams one column every IDLE_TICKS_PER_PHASE ticks (~1.3 seconds), so
//   the stars visibly move left past the chasing ship instead of just twinkling in
//   place; and one `>` presence marker per live worker rides the same top row as
//   a band that drifts right on its own cadence, so those markers flow right past the
//   saucer instead of in lockstep with it.
// - WORKING (a run is thinking): the sprite becomes the single-row compact `=( * )`
//   saucer (yellow) on the banner row - the two-row pose is not rendered in warp - the
//   saucer sweeps right one column every TICKS_PER_MOVE ticks (~880ms per column)
//   across the full track, wrapping marquee-style back to the left edge when it
//   crosses the right edge so it never parks, the starfield advances
//   WORKING_PHASES_PER_TICK phases per tick (faster than the idle stream), and the
//   field renders as warp streaks streaming left past the sprite.
// - Settle: setWorking(false) relaxes the sprite back to the two-row rest pose, returns the
//   stars to the idle cadence immediately, and eases the movement pace back into the
//   slow idle drift: the next few moves run at graduated intervals that lengthen by
//   one tick per move until they reach the drift pace, always moving exactly one
//   column per move and never teleporting. The whole ease is bounded to
//   SETTLE_EASE_MOVES moves, after which the marquee drift continues indefinitely.
//
// Presence markers are opt-in with the variant itself: they exist only on this
// spaceship, which config/calm-ship must select, and a home that never selected it
// renders nothing new. The marker source is the home's own semantic busy-state records,
// read on a slow background tick (~11 seconds) rather than per frame, so rendering a
// frame stays pure string building with no filesystem, shell, or network access. A
// home with nothing running yields no markers and the plain banner.
//
// Ticks, not wall-clock timestamps, drive every state change, so tests can seek time
// exactly. One scheduler drives the star clock, the saucer clock, and the idle
// presence read; all stop together when the widget is disposed.
//
// Continuity: one caller-owned animation instance survives hide/show within the same
// Pi session and Calm extension lifetime. Disposing the widget freezes column,
// starfield phase, movement countdown, and mode transition state without advancing
// them for hidden wall time. The next working period resumes from that exact logical
// state, including mid-drift and mid-warp. A fresh session or new extension lifetime
// calls reset() and starts at the left edge. State is never a module-level or
// process-global singleton.
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import type { Component, TUI } from "@earendil-works/pi-tui";

// The idle rest pose is two rows: the three-cell `(|)` saucer chevron over the
// three-cell `|^|` hull. The `|` reads as the ship's dome/antenna; the pair are the
// same width, so the hull sits directly beneath the saucer as they sweep.
const SAUCER_IDLE = "(|)";
const SAUCER_IDLE_WIDTH = SAUCER_IDLE.length;
const HULL = "|^|";
const HULL_WIDTH = HULL.length;
// The compact single-row working sprite: hull stroke trailing on the left, dome cockpit
// forward on the right, so the saucer reads as facing right while it cruises. The warp
// keeps the starred cockpit `( * )`.
const WARP_SPRITE = "=( * )";
const WARP_WIDTH = WARP_SPRITE.length;

// Bounded deterministic fixed-cell starfield phases. Every entry is exactly one
// column. The unit is deliberately asymmetric (star, dot, gap, dot) so a phase step
// SLIDES the whole pattern one column instead of only inverting it in place: the old
// symmetric `* . * .` unit just blinked (each cell flipped between `*` and `.`), while
// this unit streams, so the idle saucer's row visibly travels left past the saucer.
const STAR_CYCLE = ["*", ".", " ", "."] as const;
// Working-mode warp streaks, one column per entry. The same phase drives both
// cycles: because the phase advances two steps per working tick, each streak glyph
// streams two columns left per tick, past the sprite, while the saucer cruises right.
const STREAK_CYCLE = [" ", "-", ".", "-"] as const;

// Standard ANSI foreground codes only: no theme lookup, 256-colour, or RGB.
const BLUE = "\u001b[34m";
const YELLOW = "\u001b[33m";
// Restores the default foreground so color never bleeds into padding or later frames.
const RESET = "\u001b[39m";

/** Scheduler period. One tick is the base unit for every clock below. */
export const CALM_WORKING_SPACESHIP_TICK_MS = 220;
/** Idle starfield cadence: one twinkle phase every Nth tick (~1.3s at 220ms). */
export const CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_PHASE = 6;
/** Idle drift cadence: one column every Nth tick (~1.5s per column, marquee loop). */
export const CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE = 7;
/** Working starfield cadence: phases advanced per tick (~110ms per phase). */
export const CALM_WORKING_SPACESHIP_WORKING_PHASES_PER_TICK = 2;
/** Working cruise cadence: one column every Nth tick (880ms per column). */
export const CALM_WORKING_SPACESHIP_TICKS_PER_MOVE = 4;
/**
 * Settle ease bound: after settling, the movement pace lengthens by one tick per move
 * for exactly this many moves before it reaches the idle drift pace, so the whole
 * transition is bounded and never jumps.
 */
export const CALM_WORKING_SPACESHIP_SETTLE_EASE_MOVES = 3;
/**
 * Presence refresh cadence: one read of the home's own busy-state records every Nth tick
 * (~11s at 220ms), so the banner never touches the filesystem per frame.
 */
export const CALM_WORKING_SPACESHIP_PRESENCE_REFRESH_TICKS = 50;
/** Blank cells between adjacent presence markers in the idle top row, so they spread out. */
export const CALM_WORKING_SPACESHIP_PRESENCE_MARKER_GAP = 2;
/**
 * Presence-band drift cadence: the band advances one column every Nth tick on its own
 * clock, distinct from the saucer's idle sweep, so the markers flow right in a
 * different rhythm than the saucer (~2.2s per column at 220ms).
 */
export const CALM_WORKING_SPACESHIP_PRESENCE_DRIFT_TICKS_PER_MOVE = 10;

export type CalmWorkingSpaceshipAnimation = {
  /** Render one frame that exactly fits `width`, clamping the track to it first. */
  render(width: number): string[];
  /** Advance one scheduler tick: the mode owns both clocks. */
  tick(): void;
  restoreLastRendered(): void;
  /** Restore the left-edge pose, idle cadence, and no settle ease. */
  reset(): void;
  /**
   * Clamp the frozen column to `width` without advancing time.
   * Used when a terminal resize lands while the working presentation is hidden.
   */
  clampToWidth(width: number): void;
  /** Current sprite column, exposed for deterministic motion assertions. */
  position(): number;
  /** Current starfield phase, exposed for deterministic twinkle and streak assertions. */
  starPhase(): number;
  /** True while a run is thinking: compact warp sprite, cruise, fast streaks. */
  isWorking(): boolean;
  /** True while the settle ease back into the drift pace is still under way. */
  isGliding(): boolean;
  /**
   * Drive the mode from the same run-visibility signals the boat consumes.
   * Settling starts the bounded pace ease back into the idle drift.
   */
  setWorking(active: boolean): void;
  /**
   * Set how many presence markers the idle top row draws: one `>` per worker whose
   * work is on the go right now. Idle only.
   */
  setPresenceCount(count: number): void;
};

/** Longest sprite start column that still fits in `width` usable cells. */
function trackSpan(width: number, working: boolean): number {
  if (working) return width >= WARP_WIDTH ? width - WARP_WIDTH : 0;
  return width >= SAUCER_IDLE_WIDTH ? width - SAUCER_IDLE_WIDTH : 0;
}

export function createCalmWorkingSpaceshipAnimation(): CalmWorkingSpaceshipAnimation {
  let position = 0;
  let span = 0;
  let phase = 0;
  let ticks = 0;
  let working = false;
  // Idle movement clock: ticks remaining until the next drift column, and the interval
  // that countdown restarts with after each move. While easing after a settle, the
  // interval lengthens by one tick per move until it reaches the drift pace.
  let nextMoveIn = CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE;
  let moveInterval = CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE;
  let easeMovesRemaining = 0;
  let presenceCount = 0;
  // Presence-band drift: the whole band slides right across the full row width, so the
  // `>` markers flow right past the saucer instead of sitting pinned to the right
  // edge. It keeps its own clock, independent of the saucer's track.
  let presenceDrift = 0;
  let presenceDriftTicks = 0;
  let width: number | undefined;
  let renderedPosition = position;
  let renderedSpan = span;
  let renderedPhase = phase;
  let renderedTicks = ticks;
  let renderedNextMoveIn = nextMoveIn;
  let renderedMoveInterval = moveInterval;
  let renderedEaseMovesRemaining = easeMovesRemaining;
  let renderedPresenceDrift = presenceDrift;
  let renderedPresenceDriftTicks = presenceDriftTicks;

  const applyWidth = (nextWidth: number): void => {
    width = nextWidth;
    if (nextWidth <= 0) {
      span = 0;
      position = 0;
      return;
    }
    span = trackSpan(nextWidth, working);
    position = Math.min(position, span);
  };

  const commitRenderedState = (): void => {
    renderedPosition = position;
    renderedSpan = span;
    renderedPhase = phase;
    renderedTicks = ticks;
    renderedNextMoveIn = nextMoveIn;
    renderedMoveInterval = moveInterval;
    renderedEaseMovesRemaining = easeMovesRemaining;
    renderedPresenceDrift = presenceDrift;
    renderedPresenceDriftTicks = presenceDriftTicks;
  };

  const restoreLastRenderedState = (): void => {
    position = renderedPosition;
    span = renderedSpan;
    phase = renderedPhase;
    ticks = renderedTicks;
    nextMoveIn = renderedNextMoveIn;
    moveInterval = renderedMoveInterval;
    easeMovesRemaining = renderedEaseMovesRemaining;
    presenceDrift = renderedPresenceDrift;
    presenceDriftTicks = renderedPresenceDriftTicks;
  };

  /** One colored field run covering absolute columns [from, from + count). */
  const field = (from: number, count: number): string => {
    if (count <= 0) return "";
    const cycle = working ? STREAK_CYCLE : STAR_CYCLE;
    let cells = "";
    for (let column = from; column < from + count; column += 1) {
      cells += cycle[(column + phase) % cycle.length];
    }
    return `${BLUE}${cells}${RESET}`;
  };

  const craft = (text: string): string => `${YELLOW}${text}${RESET}`;

  // Presence band, right-aligned at drift 0: one `>` cell per live worker, the whole
  // band anchored to the right edge, then slid right by the current drift and wrapped
  // across the full width, so the band flows right over time. When the row is too
  // narrow for every marker, keep the rightmost ones and drop the excess.
  const presenceMarkerColumns = (width: number): number[] => {
    const placed: number[] = [];
    if (presenceCount === 0 || width <= 0) return placed;
    const gap = CALM_WORKING_SPACESHIP_PRESENCE_MARKER_GAP;
    const kept = Math.min(presenceCount, Math.max(0, Math.floor((width + gap) / (gap + 1))));
    if (kept === 0) return placed;
    const start = width - (kept + (kept - 1) * gap);
    for (let index = 0; index < kept; index += 1) {
      placed.push((start + index * (gap + 1) + presenceDrift) % width);
    }
    return placed;
  };

  // The idle top (saucer) row: a sparse blue dot field with the saucer drawn over it.
  // The dots sit on absolute columns, so the sparse pattern stays stable as the
  // saucer sweeps instead of sliding with it.
  const saucerRow = (width: number): string => {
    const markerColumns = new Set(presenceMarkerColumns(width));
    let cells = "";
    for (let column = 0; column < width; column += 1) {
      if (column >= position && column < position + SAUCER_IDLE_WIDTH) {
        cells += YELLOW + SAUCER_IDLE[column - position] + RESET;
      } else if (markerColumns.has(column)) {
        cells += ">" + RESET;
      } else {
        cells += BLUE + (column % 3 === 0 ? "." : " ") + RESET;
      }
    }
    return cells;
  };

  return {
    position: () => position,
    starPhase: () => phase,
    isWorking: () => working,
    isGliding: () => easeMovesRemaining > 0,

    restoreLastRendered: restoreLastRenderedState,

    reset(): void {
      position = 0;
      span = 0;
      phase = 0;
      ticks = 0;
      working = false;
      nextMoveIn = CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE;
      moveInterval = CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE;
      easeMovesRemaining = 0;
      presenceDrift = 0;
      presenceDriftTicks = 0;
      width = undefined;
      commitRenderedState();
    },

    clampToWidth(nextWidth: number): void {
      applyWidth(nextWidth);
    },

    setWorking(active: boolean): void {
      if (active === working) {
        // A repeated start inside one logical run must not restart the cruise.
        return;
      }
      working = active;
      if (active) {
        easeMovesRemaining = 0;
      } else {
        // Settle: ease the pace from the cruise cadence back into the drift cadence.
        // The first eased move runs at the cruise pace, then each later move waits one
        // tick longer, so the transition is smooth, bounded, and never teleports.
        easeMovesRemaining = CALM_WORKING_SPACESHIP_SETTLE_EASE_MOVES;
        moveInterval = CALM_WORKING_SPACESHIP_TICKS_PER_MOVE;
        nextMoveIn = CALM_WORKING_SPACESHIP_TICKS_PER_MOVE;
      }
      // The track bound depends on the sprite the mode renders.
      if (width !== undefined) applyWidth(width);
    },

    setPresenceCount(count: number): void {
      presenceCount = count;
    },

    tick(): void {
      ticks += 1;
      if (working) {
        phase = (phase + CALM_WORKING_SPACESHIP_WORKING_PHASES_PER_TICK) % STAR_CYCLE.length;
        if (ticks % CALM_WORKING_SPACESHIP_TICKS_PER_MOVE !== 0) return;
        if (span <= 0) {
          position = 0;
          return;
        }
        // Warp marquee: keep sweeping right across the full track at the working
        // cadence, wrapping back to the left edge after the right edge, so the
        // thinking saucer never parks.
        position += 1;
        if (position > span) position = 0;
        return;
      }
      // Idle and easing share the slow idle twinkle cadence.
      if (ticks % CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_PHASE === 0) {
        phase = (phase + 1) % STAR_CYCLE.length;
      }
      // The presence band drifts right on its own clock, distinct from the saucer's
      // sweep, so the markers flow right in a different rhythm rather than in
      // lockstep with it.
      presenceDriftTicks += 1;
      if (presenceDriftTicks >= CALM_WORKING_SPACESHIP_PRESENCE_DRIFT_TICKS_PER_MOVE) {
        presenceDriftTicks = 0;
        if (width !== undefined && width > 0) {
          presenceDrift = (presenceDrift + 1) % width;
        }
      }
      nextMoveIn -= 1;
      if (nextMoveIn > 0) return;
      // Marquee drift: always one column right, wrapping to the left edge after the
      // right edge, so the sweep is continuous and never reverses.
      if (span > 0) {
        position += 1;
        if (position > span) position = 0;
      }
      if (easeMovesRemaining > 0) {
        easeMovesRemaining -= 1;
        moveInterval = Math.min(CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE, moveInterval + 1);
      } else {
        moveInterval = CALM_WORKING_SPACESHIP_IDLE_TICKS_PER_MOVE;
      }
      nextMoveIn = moveInterval;
    },

    render(nextWidth: number): string[] {
      if (nextWidth <= 0) return [];

      // A resize lands here before the next frame, so recompute and clamp the track
      // immediately rather than trusting a position measured against the old width.
      applyWidth(nextWidth);

      let frame: string[];
      if (working) {
        // Warp is the compact single-row sprite: streaks stream left past it. Too
        // narrow for even the sprite, the bare streak field remains.
        frame =
          nextWidth >= WARP_WIDTH
            ? [
                field(0, position) +
                  craft(WARP_SPRITE) +
                  field(position + WARP_WIDTH, nextWidth - position - WARP_WIDTH),
              ]
            : [field(0, nextWidth)];
      } else if (nextWidth >= SAUCER_IDLE_WIDTH) {
        // Two-row rest pose: the `(|)` saucer rides a quiet dotted row while the
        // `|^|` hull below keeps the streaming starfield (the asymmetric cycle slides,
        // so the stars visibly move left past the chasing ship). The saucer and hull
        // are both three cells wide, so the hull centers directly beneath the saucer.
        // The presence markers overlay that same top row, drawn before the saucer so
        // the sweeping saucer always passes in front of a marker it crosses.
        frame = [
          saucerRow(nextWidth),
          field(0, position) +
            craft(HULL) +
            field(position + HULL_WIDTH, nextWidth - position - HULL_WIDTH),
        ];
      } else {
        // Too narrow for even the hull: a bare deterministic starfield stays.
        frame = [field(0, nextWidth)];
      }

      commitRenderedState();
      return frame;
    },
  };
}

/**
 * Build the Calm banner widget bound to one caller-owned animation.
 * Pi disposes the previous component before installing a replacement under the same
 * key and when it clears extension widgets, so the single scheduler driving both
 * cadences cannot outlive the widget or duplicate. Disposing freezes the shared
 * animation in place; the next widget bound to the same animation resumes without
 * applying hidden wall time.
 * `presenceSource` is optional: without it the idle row keeps its plain dotted fill,
 * and with it the source is called once at install and then only on the slow refresh
 * tick, so no caller can put a state read in the render path.
 */
export function createCalmWorkingSpaceshipWidget(
  tui: TUI,
  animation: CalmWorkingSpaceshipAnimation = createCalmWorkingSpaceshipAnimation(),
  presenceSource?: () => number,
): Component & { dispose(): void } {
  let disposed = false;
  let presenceTicks = 0;
  // The slow state read is the only filesystem access in this presentation, and it
  // happens here on the schedule tick, never inside render(). A failed read leaves the
  // last markers in place rather than breaking the banner.
  const refreshPresence = (): void => {
    if (!presenceSource) return;
    try {
      animation.setPresenceCount(presenceSource());
    } catch {
      // Keep the last known markers; a state read must never break the banner.
    }
  };
  refreshPresence();
  const timer = setInterval(() => {
    if (disposed) return;
    animation.tick();
    presenceTicks += 1;
    if (presenceTicks % CALM_WORKING_SPACESHIP_PRESENCE_REFRESH_TICKS === 0) refreshPresence();
    tui.requestRender();
  }, CALM_WORKING_SPACESHIP_TICK_MS);
  // The animation must never keep Pi's process alive on its own.
  timer.unref?.();

  return {
    render: (widgetWidth) => (disposed ? [] : animation.render(widgetWidth)),
    // Every frame is rebuilt from fixed standard ANSI codes, so there is no cache.
    invalidate: () => {},
    dispose: () => {
      if (disposed) return;
      disposed = true;
      clearInterval(timer);
      animation.restoreLastRendered();
    },
  };
}

/** The semantic busy-state record version the reader accepts. */
const CALM_WORKING_SPACESHIP_BUSY_STATE_VERSION = "v1";
/** The one busy-state token that proves a live turn. */
const CALM_WORKING_SPACESHIP_BUSY_STATE_LIVE = "busy";
/** The full documented state vocabulary; anything else is not a record. */
const CALM_WORKING_SPACESHIP_BUSY_STATES = new Set(["busy", "idle", "unknown"]);
/** A documented token field value. */
const CALM_WORKING_SPACESHIP_BUSY_TOKEN_RE = /^[A-Za-z0-9._-]+$/;
/** A documented numeric field value. */
const CALM_WORKING_SPACESHIP_BUSY_NUMBER_RE = /^[0-9]+$/;

/**
 * The state token of one valid `state/<id>.busy-state` record, or undefined for a
 * missing, unreadable, malformed, or unrecognised record. `bin/fm-busy-lib.sh` owns the
 * one-line grammar, so the reader accepts exactly its documented fields and tokens.
 */
function busyStateOfRecord(record: string): string | undefined {
  const line = record.replace(/\n$/, "");
  if (line.trim().length === 0 || line.includes("\n")) return undefined;
  const fields = line.trim().split(/ +/);
  if (fields[0] !== CALM_WORKING_SPACESHIP_BUSY_STATE_VERSION) return undefined;
  const values = new Map<string, string>();
  for (const field of fields.slice(1)) {
    const separator = field.indexOf("=");
    if (separator <= 0) return undefined;
    const key = field.slice(0, separator);
    switch (key) {
      case "gen":
      case "seq":
      case "state":
      case "source":
      case "event":
      case "ts":
        values.set(key, field.slice(separator + 1));
        break;
      default:
        return undefined;
    }
  }
  const gen = values.get("gen") ?? "";
  const seq = values.get("seq") ?? "";
  const state = values.get("state") ?? "";
  const source = values.get("source") ?? "";
  const event = values.get("event") ?? "";
  const ts = values.get("ts") ?? "";
  if (!CALM_WORKING_SPACESHIP_BUSY_TOKEN_RE.test(gen)) return undefined;
  if (!CALM_WORKING_SPACESHIP_BUSY_TOKEN_RE.test(source)) return undefined;
  if (!CALM_WORKING_SPACESHIP_BUSY_TOKEN_RE.test(event)) return undefined;
  if (!CALM_WORKING_SPACESHIP_BUSY_NUMBER_RE.test(seq)) return undefined;
  if (!CALM_WORKING_SPACESHIP_BUSY_NUMBER_RE.test(ts)) return undefined;
  if (!CALM_WORKING_SPACESHIP_BUSY_STATES.has(state)) return undefined;
  return state;
}

/**
 * Count the home's live workers from its own semantic busy-state records, one
 * `state/<id>.busy-state` file per tracked worker. A record whose state token is busy
 * draws one mark; idle, unknown, missing, unreadable, malformed, and unrecognised
 * records draw none. One directory listing and one small file read per tracked worker
 * on the caller's slow tick, with no shell-out or network access. A missing or
 * unreadable state directory yields zero, so a home with nothing running shows the
 * bare banner.
 */
export function readCalmPresenceMarkerCount(stateDir: string): number {
  let entries: string[];
  try {
    entries = readdirSync(stateDir);
  } catch {
    return 0;
  }
  let count = 0;
  for (const entry of entries) {
    if (!entry.endsWith(".busy-state")) continue;
    try {
      const state = busyStateOfRecord(readFileSync(join(stateDir, entry), "utf8"));
      if (state === CALM_WORKING_SPACESHIP_BUSY_STATE_LIVE) count += 1;
    } catch {
      // An unreadable record draws no mark.
    }
  }
  return count;
}
