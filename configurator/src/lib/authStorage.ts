/**
 * Where the configurator keeps its login (token, user, tenant, onboarding
 * phase): THIS browser tab only (sessionStorage), like digit-ui's employee and
 * citizen logins (#224, VAPT "Insecure Session Management").
 *
 * Older builds kept it in localStorage, which every tab shares and which
 * survives closing the browser, so an admin's token outlived the session and
 * any script on the site could read it. On start-up such a copy is moved into
 * this tab once and deleted, so an operator working when the update lands is
 * not thrown out, and no copy outlives the first page load after it. Closing
 * the tab then ends the login; a new tab asks for it again.
 */
export const AUTH_STORAGE_KEY = 'crs-auth-state';

/**
 * The saved login without the user's contact details. Nothing restored from it
 * needs them (the server takes the user from the token), so the tab never
 * holds the admin's mobile number or email in clear text. Null when the value
 * is not a login this app wrote: such a value is not kept at all.
 */
export function withoutContactDetails(json: string): string | null {
  let parsed: unknown;
  try {
    parsed = JSON.parse(json);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== 'object') return null;
  const login = parsed as { user?: Record<string, unknown> };
  if (login.user && typeof login.user === 'object') {
    const user = { ...login.user };
    delete user.mobileNumber;
    delete user.emailId;
    if ('email' in user) user.email = '';
    login.user = user;
  }
  return JSON.stringify(login);
}

/** Reads this tab's saved login (raw JSON), adopting an older build's copy once. */
export function readSavedAuth(): string | null {
  try {
    const legacy = localStorage.getItem(AUTH_STORAGE_KEY);
    if (legacy !== null) {
      localStorage.removeItem(AUTH_STORAGE_KEY);
      const adopted = withoutContactDetails(legacy);
      if (adopted !== null && sessionStorage.getItem(AUTH_STORAGE_KEY) === null) sessionStorage.setItem(AUTH_STORAGE_KEY, adopted);
    }
  } catch {
    /* storage blocked: nothing to move */
  }
  try {
    return sessionStorage.getItem(AUTH_STORAGE_KEY);
  } catch {
    return null;
  }
}

/** Saves this tab's login. Never throws: a full or blocked store must not break the app. */
export function saveAuth(json: string): void {
  const login = withoutContactDetails(json);
  if (login === null) return;
  try {
    sessionStorage.setItem(AUTH_STORAGE_KEY, login);
  } catch {
    /* storage blocked: the login lasts until reload */
  }
}

/** Removes the login from this tab, and any copy an older build left behind. */
export function clearSavedAuth(): void {
  for (const store of [sessionStorage, localStorage]) {
    try {
      store.removeItem(AUTH_STORAGE_KEY);
    } catch {
      /* storage blocked: nothing to remove */
    }
  }
}
