// The timeline's APPLY row shows the complainant whenever someone else recorded
// the filing: the chatbot's service account (WhatsApp), the citizen portal's
// adapter, or a reception officer registering a complaint on a citizen's behalf.
// A citizen filing for themselves is already the actor and is left alone.

/**
 * The person the timeline's APPLY row shows instead of its recorded actor, or
 * null to keep the actor. The row shows the complainant, carrying their uuid
 * so the masking and hiding rules treat it as the complainant.
 */
export const applyRowFiler = (instance, { complainant, complainantUuid, isComplainant, citizenLabel }) =>
  instance?.action === "APPLY" &&
    complainantUuid &&
    instance?.assigner?.uuid &&
    !isComplainant(instance.assigner)
    ? { ...complainant, name: complainant?.name || citizenLabel, uuid: complainantUuid }
    : null;
