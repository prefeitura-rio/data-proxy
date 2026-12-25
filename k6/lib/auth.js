import http from "k6/http";
import encoding from "k6/encoding";
import {
  OIDC_CLIENT_SECRET,
  OIDC_TOKEN_URL,
  OIDC_USER_CLIENT_ID,
  TOKEN_REFRESH_SECONDS,
} from "./env.js";
import { isRecord, safeJson } from "./http.js";
/**
 * Requests a token of one OIDC client with the client credentials grant.
 * @param {string} clientId
 * @returns {{ token: string; lifetime: number }} The token and its lifetime in seconds.
 */
export function requestToken(clientId) {
  const response = http.post(OIDC_TOKEN_URL, {
    grant_type: "client_credentials",
    client_id: clientId,
    client_secret: OIDC_CLIENT_SECRET,
  });
  const body = safeJson(response);
  if (response.status === 200 && isRecord(body) && typeof body.access_token === "string") {
    return {
      token: body.access_token,
      lifetime: typeof body.expires_in === "number" ? body.expires_in : 300,
    };
  }
  throw new Error(`Token request failed for ${clientId}: ${response.status}`);
}

/**
 * Requests a fresh token and returns only the token, without a cache.
 * @param {string} [clientId] The OIDC client. The default is the data client.
 * @returns {string}
 */
export function fetchToken(clientId = OIDC_USER_CLIENT_ID) {
  return requestToken(clientId).token;
}

/** @type {Record<string, { token: string; expiresAt: number }>} */
const sessions = {};
/**
 * Returns the token of a client from the cache of the virtual user. It requests a new one shortly before the old one expires.
 * @param {string} clientId
 * @returns {string}
 */
export function clientToken(clientId) {
  const session = sessions[clientId];
  if (session !== undefined && Date.now() < session.expiresAt) {
    return session.token;
  }
  const { token, lifetime } = requestToken(clientId);
  sessions[clientId] = {
    token,
    expiresAt: Date.now() + (lifetime - TOKEN_REFRESH_SECONDS) * 1000,
  };
  return token;
}

/**
 * Decodes the claims of a JWT without a check of its signature. The suites use it to read claims, never to trust them.
 * @param {string} token
 * @returns {Record<string, unknown>}
 */
function decodeClaims(token) {
  const payload = token.split(".")[1];
  if (payload === undefined) throw new Error("The token is not a JWT: it has no payload segment");

  const claims = JSON.parse(encoding.b64decode(payload, "rawurl", "s"));
  return isRecord(claims) ? claims : {};
}

/**
 * Returns the claims of the current token of a client.
 * @param {string} clientId
 * @returns {Record<string, unknown>}
 */
export function tokenClaims(clientId) {
  return decodeClaims(clientToken(clientId));
}

/**
 * Returns the current token of the data client.
 * @returns {string}
 */
export function userToken() {
  return clientToken(OIDC_USER_CLIENT_ID);
}
