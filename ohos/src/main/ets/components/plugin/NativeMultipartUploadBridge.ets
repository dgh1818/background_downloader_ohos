import backgroundDownloaderUpload from 'libbackground_downloader_upload.so';

export interface NativeMultipartUploadRequestArgs {
  method: string;
  url: string;
  headersJson: string;
  fieldsJson: string;
  fileFieldNamesJson: string;
  filePathsJson: string;
  fileNamesJson: string;
  fileContentTypesJson: string;
  caBundlePath: string;
  certPath: string;
  keyPath: string;
  certType: string;
  keyPassword: string;
  connectTimeoutMs: number;
  readTimeoutMs: number;
}

interface NativeMultipartUploadRequest extends NativeMultipartUploadRequestArgs {
  requestId: number;
}

export interface NativeMultipartUploadEvent {
  type: string;
  requestId: number;
  bytesSent?: number;
  totalBytes?: number;
  statusCode?: number;
  headersJson?: string;
  body?: string;
  code?: string;
  message?: string;
}

export interface NativeMultipartUploadProgressInfo {
  requestId: number;
  bytesSent: number;
  totalBytes: number;
}

export interface NativeMultipartUploadResponse {
  requestId: number;
  statusCode: number;
  headersJson: string;
  body: string;
}

export interface NativeMultipartUploadFailure {
  requestId: number;
  code: string;
  message: string;
}

export interface NativeMultipartUploadOperation {
  requestId: number;
  completion: Promise<NativeMultipartUploadResponse>;
}

interface NativeMultipartUploadModule {
  libraryVersion(): number;
  sendMultipartRequestAsync(request: NativeMultipartUploadRequest, onEvent: (event: NativeMultipartUploadEvent) => void): number;
  cancelMultipartRequest(requestId: number): number;
}

const nativeModule = backgroundDownloaderUpload as NativeMultipartUploadModule;
let nextNativeMultipartRequestId = 1;

function createNextRequestId(): number {
  const currentRequestId = nextNativeMultipartRequestId;
  nextNativeMultipartRequestId += 1;
  return currentRequestId;
}

export function startNativeMultipartUpload(
  requestArgs: NativeMultipartUploadRequestArgs,
  onProgress: (info: NativeMultipartUploadProgressInfo) => void,
): NativeMultipartUploadOperation {
  const requestId = createNextRequestId();
  const request: NativeMultipartUploadRequest = {
    requestId,
    method: requestArgs.method,
    url: requestArgs.url,
    headersJson: requestArgs.headersJson,
    fieldsJson: requestArgs.fieldsJson,
    fileFieldNamesJson: requestArgs.fileFieldNamesJson,
    filePathsJson: requestArgs.filePathsJson,
    fileNamesJson: requestArgs.fileNamesJson,
    fileContentTypesJson: requestArgs.fileContentTypesJson,
    caBundlePath: requestArgs.caBundlePath,
    certPath: requestArgs.certPath,
    keyPath: requestArgs.keyPath,
    certType: requestArgs.certType,
    keyPassword: requestArgs.keyPassword,
    connectTimeoutMs: requestArgs.connectTimeoutMs,
    readTimeoutMs: requestArgs.readTimeoutMs,
  };

  let settled = false;
  let resolveCompletion: (response: NativeMultipartUploadResponse) => void = () => {};
  let rejectCompletion: (failure: NativeMultipartUploadFailure) => void = () => {};
  const completion = new Promise<NativeMultipartUploadResponse>((resolve, reject) => {
    resolveCompletion = resolve;
    rejectCompletion = reject;
  });

  const dispatchStatus = nativeModule.sendMultipartRequestAsync(request, (event: NativeMultipartUploadEvent) => {
    if (event.requestId !== requestId || settled) {
      return;
    }

    switch (event.type) {
      case 'progress':
        onProgress({
          requestId,
          bytesSent: event.bytesSent ?? 0,
          totalBytes: event.totalBytes ?? 0,
        });
        return;
      case 'success':
        settled = true;
        resolveCompletion({
          requestId,
          statusCode: event.statusCode ?? 0,
          headersJson: event.headersJson ?? '{}',
          body: event.body ?? '',
        });
        return;
      default:
        settled = true;
        rejectCompletion({
          requestId,
          code: event.code ?? 'UPLOAD_FAILED',
          message: event.message ?? 'Multipart upload failed.',
        });
        return;
    }
  });

  if (dispatchStatus !== 0) {
    settled = true;
    rejectCompletion({
      requestId,
      code: 'UPLOAD_DISPATCH_FAILED',
      message: `Failed to start multipart upload (status=${dispatchStatus}).`,
    });
  }

  return {
    requestId,
    completion,
  };
}

export function cancelNativeMultipartUpload(requestId: number): boolean {
  return nativeModule.cancelMultipartRequest(requestId) === 0;
}
