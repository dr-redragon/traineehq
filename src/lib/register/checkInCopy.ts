/**
 * Wording on the public check-in page for an event made in The Register app.
 * Kept in step with register-app/src/components/register/settings/OptionPages.tsx.
 */

/** Days after an event that an address nobody consented to keep is deleted. */
export const RETENTION_DAYS = 90;

/** What a delegate is told about their email at sign-in. */
export function privacyLine(hasBoxes: boolean): string {
  return hasBoxes
    ? "Your email is only used to send your certificate and information about this event, unless you tick a box below."
    : "Your email is only used to send your certificate and information about this event.";
}
