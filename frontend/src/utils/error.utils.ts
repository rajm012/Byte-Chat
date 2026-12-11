/**
 * Human-readable message for a failed API call.
 *
 * Prefers the server's own message (e.g. "Invalid credentials") over axios's
 * generic "Request failed with status code 401". Falls back to a network hint
 * when the request never got a response, then to the given fallback.
 */
export function getApiErrorMessage(err: unknown, fallback: string): string {
  if (typeof err === 'object' && err !== null) {
    const e = err as {
      response?: { data?: { message?: unknown } };
      request?: unknown;
      message?: unknown;
    };

    const serverMessage = e.response?.data?.message;
    if (typeof serverMessage === 'string' && serverMessage.trim()) {
      return serverMessage;
    }

    if (!e.response && e.request) {
      return 'Could not reach the server. Check your connection and try again.';
    }

    if (!e.response && typeof e.message === 'string' && e.message.trim()) {
      return e.message;
    }
  }
  return fallback;
}
