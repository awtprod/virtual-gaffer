/** An error that maps directly onto a contract error response. */
export class HttpError extends Error {
  status: number;
  code: string;
  headers: Record<string, string>;

  constructor(status: number, code: string, message: string, headers: Record<string, string> = {}) {
    super(message);
    this.name = "HttpError";
    this.status = status;
    this.code = code;
    this.headers = headers;
  }
}

/** The client went away before the request body was complete. No response can be sent. */
export class ClientAbortedError extends Error {
  constructor(message = "client aborted the request") {
    super(message);
    this.name = "ClientAbortedError";
  }
}

/** The model call failed in a way the caller should surface as 502 model_unavailable. */
export class ModelError extends Error {
  retryable: boolean;

  constructor(message: string, retryable: boolean) {
    super(message);
    this.name = "ModelError";
    this.retryable = retryable;
  }
}

export const badRequest = (message: string) => new HttpError(400, "invalid_request", message);
