import { notifyKey } from './Notification.vue'

/**
 * The set of error messages that indicate a CSRF validation failure.
 */
const CSRF_ERRORS = new Set(['Missing CSRF token', 'Invalid CSRF token', 'CSRF token expired'])

let csrfToken = null

/**
 * Get the CSRF token the server expects on changes made from a non-localhost page.
 * The server keeps one token per user, so another tab or device can replace it: refresh on demand.
 *
 * @param {boolean} refresh - Ask the server for a new token.
 * @returns {Promise<string|null>} The token, or null if none could be fetched (e.g. before first setup).
 */
async function getCsrfToken(refresh) {
  if (!csrfToken || refresh) {
    try {
      const response = await fetch('./api/csrf-token')
      csrfToken = response.ok ? (await response.json()).csrf_token : null
    } catch (e) {
      console.debug('apiFetch: no CSRF token available', e)
      csrfToken = null
    }
  }
  return csrfToken
}

/**
 * Read the JSON error of a 400 response, if any.
 *
 * @param {Response} response - The fetch Response.
 * @returns {Promise<string|null>} The error message.
 */
async function errorOf(response) {
  if (response.status !== 400) {
    return null
  }
  try {
    return (await response.clone().json()).error ?? null
  } catch (e) {
    console.debug('apiFetch: response body is not JSON', e)
    return null
  }
}

/**
 * Wrapper around the native fetch that sends the CSRF token on changes, retries once with a
 * fresh token when it was rejected, and shows a notification if it still fails.
 *
 * @param {string} url - The URL to fetch.
 * @param {RequestInit} [options] - Standard fetch options.
 * @returns {Promise<Response>} The fetch Response.
 */
export async function apiFetch(url, options = {}) {
  const method = (options.method || 'GET').toUpperCase()
  if (method === 'GET' || method === 'HEAD') {
    return fetch(url, options)
  }

  const send = async (refresh) => {
    const headers = new Headers(options.headers)
    const token = await getCsrfToken(refresh)
    if (token) {
      headers.set('X-CSRF-Token', token)
    }
    return fetch(url, { ...options, headers })
  }

  let response = await send(false)
  if (CSRF_ERRORS.has(await errorOf(response))) {
    response = await send(true)
    if (CSRF_ERRORS.has(await errorOf(response))) {
      notifyKey.error('_common.csrf_error_desc', '_common.csrf_error')
    }
  }

  return response
}
