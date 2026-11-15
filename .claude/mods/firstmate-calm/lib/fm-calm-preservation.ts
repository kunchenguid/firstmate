// Pi Calm policy for deciding whether mid-turn assistant text is substantive.
// The Pi extension reaches this implementation through its tracked symlink.
// Claude Code leaves all assistant text visible without applying this policy.

/** The minimum trimmed text length preserved from a mid-turn assistant message. */
export const CALM_PRESERVE_MIN_CHARS = 240;

/** Whether mid-turn assistant text is substantive enough to remain visible. */
export function calmTextIsSubstantive(text: string): boolean {
  return text.includes("\n") || text.trim().length >= CALM_PRESERVE_MIN_CHARS;
}
