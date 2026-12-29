/**
 * The configurator's login lives in this tab only (#224). The point of these
 * tests: no admin token is ever written to localStorage, and a copy an older
 * build left there is taken into the tab once and then gone, so it cannot
 * outlive the first page load after the update.
 */
import { describe, it, expect, beforeEach } from 'vitest';
import { AUTH_STORAGE_KEY, readSavedAuth, saveAuth, clearSavedAuth } from './authStorage';

const LOGIN = JSON.stringify({ isAuthenticated: true, authToken: 'tok', user: { name: 'Admin' }, tenant: 'ke' });

describe('authStorage', () => {
  beforeEach(() => {
    window.localStorage.clear();
    window.sessionStorage.clear();
  });

  it('saves the login in this tab only, never in localStorage', () => {
    saveAuth(LOGIN);
    expect(window.sessionStorage.getItem(AUTH_STORAGE_KEY)).toBe(LOGIN);
    expect(window.localStorage.getItem(AUTH_STORAGE_KEY)).toBeNull();
    expect(readSavedAuth()).toBe(LOGIN);
  });

  it('has nothing to restore in a new tab', () => {
    expect(readSavedAuth()).toBeNull();
  });

  it("takes an older build's localStorage copy into the tab once, and deletes it", () => {
    window.localStorage.setItem(AUTH_STORAGE_KEY, LOGIN);
    expect(readSavedAuth()).toBe(LOGIN);
    expect(window.localStorage.getItem(AUTH_STORAGE_KEY)).toBeNull();
    expect(window.sessionStorage.getItem(AUTH_STORAGE_KEY)).toBe(LOGIN);
  });

  it("keeps this tab's own login over an older build's copy, and still deletes the copy", () => {
    const mine = JSON.stringify({ isAuthenticated: true, authToken: 'mine' });
    window.sessionStorage.setItem(AUTH_STORAGE_KEY, mine);
    window.localStorage.setItem(AUTH_STORAGE_KEY, LOGIN);
    expect(readSavedAuth()).toBe(mine);
    expect(window.localStorage.getItem(AUTH_STORAGE_KEY)).toBeNull();
  });

  it('clearing removes the login from the tab and any leftover copy', () => {
    saveAuth(LOGIN);
    window.localStorage.setItem(AUTH_STORAGE_KEY, LOGIN);
    clearSavedAuth();
    expect(window.sessionStorage.getItem(AUTH_STORAGE_KEY)).toBeNull();
    expect(window.localStorage.getItem(AUTH_STORAGE_KEY)).toBeNull();
  });

  it('never keeps the admin\'s mobile number or email in the tab', () => {
    const withContact = JSON.stringify({ isAuthenticated: true, authToken: 'tok', tenant: 'mz',
      user: { name: 'Admin', email: 'admin@example.org', mobileNumber: '840000001', emailId: 'admin@example.org', roles: ['ADMIN'] } });
    saveAuth(withContact);
    const stored = window.sessionStorage.getItem(AUTH_STORAGE_KEY) ?? '';
    expect(stored).not.toContain('840000001');
    expect(stored).not.toContain('admin@example.org');
    expect(JSON.parse(stored).user).toEqual({ name: 'Admin', email: '', roles: ['ADMIN'] });
    expect(JSON.parse(stored).authToken).toBe('tok');
  });

  it('drops contact details from an older build\'s copy when taking it into the tab', () => {
    window.localStorage.setItem(AUTH_STORAGE_KEY, JSON.stringify({ authToken: 'tok', user: { name: 'Admin', mobileNumber: '840000001' } }));
    const restored = readSavedAuth() ?? '';
    expect(restored).not.toContain('840000001');
    expect(JSON.parse(restored).user).toEqual({ name: 'Admin' });
    expect(window.localStorage.getItem(AUTH_STORAGE_KEY)).toBeNull();
  });

  it('does not keep a value that is not a login', () => {
    saveAuth('not json');
    expect(window.sessionStorage.getItem(AUTH_STORAGE_KEY)).toBeNull();
  });
});
