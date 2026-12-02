import { common, sendableContextManager } from '@kit.AbilityKit';
import { collections, ErrorEvent, MessageEvents, ThreadWorkerGlobalScope, util, worker } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';
import { preferences } from '@kit.ArkData';
import {
  ExceptionType,
  ResumeData,
  Task,
  TaskException,
  TaskStatus
} from '../../../../../../src/main/ets/components/plugin/Models';
import { TaskWorker, TaskWorkerKey } from '../../../../../../src/main/ets/components/plugin/TaskWorker';
import BDPlugin, { WorkerCommand, WorkerShareableData } from '../../../../../../src/main/ets/components/plugin/BDPlugin';
import {
  NativeMultipartUploadFailure,
  NativeMultipartUploadProgressInfo,
  NativeMultipartUploadResponse,
  cancelNativeMultipartUpload,
  startNativeMultipartUpload
} from '../../../../../../src/main/ets/components/plugin/NativeMultipartUploadBridge';
import { NotificationConfig } from '../../../../../../src/main/ets/components/plugin/Notifications';
import { ImmichRequestState, ImmichTlsState } from '../../../../../../src/main/ets/components/plugin/ImmichRequestState';
import { fileIo as fs } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';

let currentRequest: http.HttpRequest | undefined;
let activeUploadWorker: UploadTaskWorker | undefined;

interface MultipartUploadFileDescriptor {
  fileFieldName: string;
  filePath: string;
  fileName: string;
  contentType: string;
  size: number;
}

/**
 * Placeholder UploadTaskWorker for HarmonyOS.
 *
 * Currently uploads are not implemented; this worker will immediately fail the task.
 * When implementing real upload, mirror the logic from Android's UploadTaskWorker:
 *  - build binary or multipart body from Task fields/fileField/mimeType
 *  - set httpOptions.method = POST/PUT, headers, content length or chunked
 *  - stream bytes via http.request/expectDataType if supported
 */
class UploadTaskWorker extends TaskWorker {
  public static UploadTaskWorkerTag = 'UploadTaskWorker';
  public tempFilePath: string = '';
  public requiredStartByte: number = 0;
  public eTag?: string;
  private expectedFileSize = -1;
  private lastProgressPct = -1;
  private lastProgressTime = 0;
  private static readonly progressPctThreshold = 1; // percent
  private static readonly progressTimeMsThreshold = 500; // ms
  private lastUploadResponse?: http.HttpResponse;
  private lastNativeMultipartResponse?: NativeMultipartUploadResponse;
  private currentNativeMultipartRequestId?: number;
  private cancelRequested = false;
  private wifiLost = false;

  constructor(
    applicationContext: common.ApplicationContext,
    workerParams: collections.Map<string, string | number | boolean | ResumeData | undefined>
  ) {
    super(applicationContext, workerParams);
  }

  public async startDoTask(): Promise<TaskStatus> {
    console.error(UploadTaskWorker.UploadTaskWorkerTag, 'startDoTask begin');
    activeUploadWorker = this;
    this.cancelRequested = false;
    try {
      const result = await this.doTask();
      console.error(UploadTaskWorker.UploadTaskWorkerTag, 'startDoTask done with status', result);
      return result;
    } finally {
      if (activeUploadWorker === this) {
        activeUploadWorker = undefined;
      }
      this.currentNativeMultipartRequestId = undefined;
      currentRequest = undefined;
    }
  }

  public cancelCurrentUpload(): void {
    this.cancelRequested = true;
    this.abortUpload();
  }

  public onWifiLost(): void {
    this.wifiLost = true;
    this.abortUpload();
  }

  private abortUpload(): void {
    const nativeMultipartRequestId = this.currentNativeMultipartRequestId;
    if (nativeMultipartRequestId !== undefined) {
      cancelNativeMultipartUpload(nativeMultipartRequestId);
    }
    try {
      currentRequest?.destroy();
    } catch (_) {
    }
  }

  // Override process: immediately fail with not-implemented error
  // eslint-disable-next-line @typescript-eslint/no-unused-vars
  override async process(httpOptions: http.HttpRequestOptions, header: Record<string, string>): Promise<TaskStatus> {
    console.error(UploadTaskWorker.UploadTaskWorkerTag, 'enter upload process');
    if (!this.task) {
      console.error(UploadTaskWorker.UploadTaskWorkerTag, 'no task available');
      return TaskStatus.failed;
    }
    this.lastUploadResponse = undefined;
    this.lastNativeMultipartResponse = undefined;

    try {
      const uploadStatus = (this.task.post?.toLowerCase() === 'binary')
        ? await this.processBinaryUpload(httpOptions, header)
        : await this.processMultipartUpload(httpOptions, header);

      switch (uploadStatus as number) {
        case TaskStatus.canceled as number:
          console.error(UploadTaskWorker.UploadTaskWorkerTag, `Canceled taskId ${this.task.taskId}`);
          return TaskStatus.canceled;
        case TaskStatus.enqueued as number:
          return TaskStatus.enqueued;
        case TaskStatus.failed as number:
          return TaskStatus.failed;
        case TaskStatus.complete as number: {
          const respHeaderMap = new Map<string, string>();
          let responseBody = '';
          let responseStatusCode = 0;
          const nativeMultipartResponse = this.lastNativeMultipartResponse as (NativeMultipartUploadResponse | undefined);
          if (nativeMultipartResponse !== undefined) {
            const nativeHeaders = this.parseResponseHeadersJson(nativeMultipartResponse.headersJson);
            nativeHeaders.forEach((value, key) => {
              respHeaderMap.set(key, value);
            });
            responseBody = nativeMultipartResponse.body;
            responseStatusCode = nativeMultipartResponse.statusCode;
          } else {
            const uploadResponse = this.lastUploadResponse as (http.HttpResponse | undefined);
            if (uploadResponse === undefined) {
              return TaskStatus.failed;
            }
            const headerObj = uploadResponse.header as Record<string, string> | undefined;
            if (headerObj) {
              const headerEntries = Object.entries(headerObj);
              for (let index = 0; index < headerEntries.length; index += 1) {
                const entry = headerEntries[index];
                respHeaderMap.set(entry[0].toLowerCase(), `${entry[1]}`);
              }
            }
            responseBody = `${uploadResponse.result ?? ''}`;
            responseStatusCode = uploadResponse.responseCode;
          }
          this.extractResponseHeaders(respHeaderMap);
          this.responseBody = responseBody;
          this.responseStatusCode = responseStatusCode;
          if (responseStatusCode >= 200 && responseStatusCode <= 206) {
            console.error(UploadTaskWorker.UploadTaskWorkerTag, `Successfully uploaded taskId ${this.task.taskId}`);
            workerPort.postMessage({
              command: 'progressUpdate',
              progress: 1.0,
              expectedFileSize: this.expectedFileSize,
              taskJson: TaskWorker.taskToJsonString(this.task),
              downloadSpeed: -1,
              timeRemaining: -1000,
            });
            return TaskStatus.complete;
          }
          console.error(
            UploadTaskWorker.UploadTaskWorkerTag,
            `Response code ${responseStatusCode} for taskId ${this.task.taskId}`
          );
          const errorContent = responseBody.length > 0 ? responseBody : undefined;
          this.taskException = new TaskException(
            ExceptionType.httpResponse,
            responseStatusCode,
            errorContent && errorContent.length > 0 ? errorContent : ''
          );
          return responseStatusCode === 404 ? TaskStatus.notFound : TaskStatus.failed;
        }
        default:
          return TaskStatus.failed;
      }
    } catch (e) {
      if (this.cancelRequested) {
        return TaskStatus.canceled;
      }
      const error = e as BusinessError;
      const message = error?.message ?? `${e}`;
      this.taskException = new TaskException(ExceptionType.general, undefined, message);
      return TaskStatus.failed;
    }
  }

  private parseResponseHeadersJson(headersJson: string): Map<string, string> {
    const parsedHeaders = new Map<string, string>();
    if (headersJson.length === 0) {
      return parsedHeaders;
    }

    try {
      const headerObject = JSON.parse(headersJson) as Record<string, string>;
      const headerEntries = Object.entries(headerObject);
      for (let index = 0; index < headerEntries.length; index += 1) {
        const entry = headerEntries[index];
        parsedHeaders.set(entry[0].toLowerCase(), `${entry[1]}`);
      }
    } catch (_) {
    }
    return parsedHeaders;
  }

  private cloneHeaderMap(header: Record<string, string>): collections.Map<string, string> {
    const headerMap = new collections.Map<string, string>();
    const headerEntries = Object.entries(header);
    for (let index = 0; index < headerEntries.length; index += 1) {
      const entry = headerEntries[index];
      headerMap.set(entry[0], `${entry[1]}`);
    }
    return headerMap;
  }

  private serializeStringMap(source: collections.Map<string, string>): string {
    const serializedEntries: Array<string> = [];
    source.forEach((value, key) => {
      serializedEntries.push(`${JSON.stringify(key)}:${JSON.stringify(`${value}`)}`);
    });
    return `{${serializedEntries.join(',')}}`;
  }

  private toHeaderRecord(source: collections.Map<string, string>): Record<string, string> {
    return JSON.parse(this.serializeStringMap(source)) as Record<string, string>;
  }

  private logHeaderMap(prefix: string, source: collections.Map<string, string>): void {
    source.forEach((value, key) => {
      console.error(UploadTaskWorker.UploadTaskWorkerTag, `${prefix} ${key}: ${value}`);
    });
  }

  private parseJsonStringArray(source: string, label: string): Array<string> | undefined {
    try {
      const parsedValues = JSON.parse(source) as Object;
      if (!Array.isArray(parsedValues)) {
        throw new Error(`${label} must be a JSON array`);
      }
      const values: Array<string> = [];
      (parsedValues as Array<Object>).forEach((value) => {
        values.push(`${value}`);
      });
      return values;
    } catch (error) {
      this.taskException = new TaskException(
        ExceptionType.general,
        undefined,
        `Failed to parse ${label}: ${error}`
      );
      return undefined;
    }
  }

  private deriveUploadFileName(filePath: string): string {
    const lastSeparatorIndex = filePath.lastIndexOf('/');
    if (lastSeparatorIndex < 0 || lastSeparatorIndex >= filePath.length - 1) {
      return filePath;
    }
    return filePath.substring(lastSeparatorIndex + 1);
  }

  private resolveMultipartUploadFiles(): Array<MultipartUploadFileDescriptor> | undefined {
    if (!this.task) {
      return undefined;
    }

    const resolvedFiles: Array<MultipartUploadFileDescriptor> = [];
    const singleFilePath = this.task.filePath(this.applicationContext!);
    if (singleFilePath.length > 0) {
      let stat: fs.Stat;
      try {
        stat = fs.statSync(singleFilePath);
      } catch (_e) {
        this.taskException = new TaskException(
          ExceptionType.fileSystem,
          undefined,
          `File to upload does not exist: ${singleFilePath}`
        );
        return undefined;
      }
      if (!stat.isFile()) {
        this.taskException = new TaskException(
          ExceptionType.fileSystem,
          undefined,
          `File to upload is not a regular file: ${singleFilePath}`
        );
        return undefined;
      }

      const derivedFileName = this.deriveUploadFileName(singleFilePath);
      this.task.filename = derivedFileName;
      resolvedFiles.push({
        fileFieldName: this.task.fileField && this.task.fileField.length > 0 ? this.task.fileField : 'file',
        filePath: singleFilePath,
        fileName: derivedFileName,
        contentType: this.task.mimeType && this.task.mimeType.length > 0
          ? this.task.mimeType
          : 'application/octet-stream',
        size: stat.size,
      });
      return resolvedFiles;
    }

    const fileFieldNames = this.parseJsonStringArray(this.task.fileField, 'multipart file fields');
    const filenames = this.parseJsonStringArray(this.task.filename, 'multipart filenames');
    const mimeTypes = this.parseJsonStringArray(this.task.mimeType, 'multipart mime types');
    if (!fileFieldNames || !filenames || !mimeTypes) {
      return undefined;
    }
    if (fileFieldNames.length === 0 || fileFieldNames.length !== filenames.length || mimeTypes.length !== filenames.length) {
      this.taskException = new TaskException(
        ExceptionType.general,
        undefined,
        'Multipart file metadata must be non-empty and the same length.'
      );
      return undefined;
    }

    const useDisplayName = fileFieldNames.includes('sidecarData') && !this.task.fields.has('filename');
    for (let index = 0; index < filenames.length; index += 1) {
      const localFilePath = this.task.filePath(this.applicationContext!, filenames[index]);
      let stat: fs.Stat;
      try {
        stat = fs.statSync(localFilePath);
      } catch (_e) {
        this.taskException = new TaskException(
          ExceptionType.fileSystem,
          undefined,
          `File to upload does not exist: ${localFilePath}`
        );
        return undefined;
      }
      if (!stat.isFile()) {
        this.taskException = new TaskException(
          ExceptionType.fileSystem,
          undefined,
          `File to upload is not a regular file: ${localFilePath}`
        );
        return undefined;
      }

      resolvedFiles.push({
        fileFieldName: fileFieldNames[index].length > 0 ? fileFieldNames[index] : `file${index + 1}`,
        filePath: localFilePath,
        fileName: useDisplayName && fileFieldNames[index] === 'assetData' && this.task.displayName.length > 0
          ? this.task.displayName
          : this.deriveUploadFileName(localFilePath),
        contentType: mimeTypes[index].length > 0 ? mimeTypes[index] : 'application/octet-stream',
        size: stat.size,
      });
    }

    return resolvedFiles;
  }

  private postMultipartProgress(progressInfo: NativeMultipartUploadProgressInfo): void {
    const totalBytes = progressInfo.totalBytes > 0 ? progressInfo.totalBytes : this.expectedFileSize;
    if (totalBytes <= 0 || !this.task) {
      return;
    }

    const progressValue = Math.min(1.0, progressInfo.bytesSent / totalBytes);
    const progressPct = Math.round(progressValue * 100);
    const now = Date.now();
    const pctDelta = this.lastProgressPct >= 0 ? Math.abs(progressPct - this.lastProgressPct) : 100;
    const timeDelta = now - this.lastProgressTime;
    if (pctDelta < UploadTaskWorker.progressPctThreshold &&
      timeDelta < UploadTaskWorker.progressTimeMsThreshold) {
      return;
    }

    this.lastProgressPct = progressPct;
    this.lastProgressTime = now;
    workerPort.postMessage({
      command: 'progressUpdate',
      progress: progressValue,
      expectedFileSize: totalBytes,
      taskJson: TaskWorker.taskToJsonString(this.task),
      downloadSpeed: -1,
      timeRemaining: -1000,
    });
  }

  private async processMultipartUpload(
    httpOptions: http.HttpRequestOptions,
    header: Record<string, string>
  ): Promise<TaskStatus> {
    if (!this.task) {
      return TaskStatus.failed;
    }
    const taskId = this.task.taskId;
    if (this.cancelRequested || TaskWorker.workerShareableData?.canceledTaskIds.has(taskId)) {
      return TaskStatus.canceled;
    }
    if (this.wifiLost) {
      return TaskStatus.enqueued;
    }
    const multipartFiles = this.resolveMultipartUploadFiles();
    if (!multipartFiles) {
      return this.cancelRequested ? TaskStatus.canceled : TaskStatus.failed;
    }

    this.expectedFileSize = 0;
    multipartFiles.forEach((file) => {
      this.expectedFileSize += file.size;
    });
    this.lastProgressPct = -1;
    this.lastProgressTime = 0;
    console.error("httpRequestMethod=" + this.task.httpRequestMethod);

    const headers = this.cloneHeaderMap(header);
    const fields = new collections.Map<string, string>();
    if (this.task.fields && this.task.fields.size > 0) {
      this.task.fields.forEach((value, key) => {
        fields.set(key, `${value}`);
      });
    }

    const fileFieldNames: Array<string> = [];
    const filePaths: Array<string> = [];
    const fileNames: Array<string> = [];
    const fileContentTypes: Array<string> = [];
    multipartFiles.forEach((file) => {
      fileFieldNames.push(file.fileFieldName);
      filePaths.push(file.filePath);
      fileNames.push(file.fileName);
      fileContentTypes.push(file.contentType);
      console.error(
        UploadTaskWorker.UploadTaskWorkerTag,
        `Uploading file field=${file.fileFieldName}, path=${file.filePath}, mimeType=${file.contentType}`
      );
    });
    this.logHeaderMap('multipart header', headers);
    const tlsState: ImmichTlsState = ImmichRequestState.loadTlsState(this.applicationContext);

    workerPort.postMessage({
      command: 'progressUpdate',
      progress: 0.0,
      expectedFileSize: this.expectedFileSize,
      taskJson: TaskWorker.taskToJsonString(this.task),
      downloadSpeed: -1,
      timeRemaining: -1000,
    });

    if (this.cancelRequested || TaskWorker.workerShareableData?.canceledTaskIds.has(taskId)) {
      return TaskStatus.canceled;
    }
    try {
      const operation = startNativeMultipartUpload(
        {
          requestId: this.workerParams?.get(TaskWorkerKey.keyRequestId) as number,
          wifiNetId: this.workerParams?.get(TaskWorkerKey.keyWifiNetId) as number,
          method: this.task.httpRequestMethod,
          url: this.task.url,
          headersJson: this.serializeStringMap(headers),
          fieldsJson: this.serializeStringMap(fields),
          fileFieldNamesJson: JSON.stringify(fileFieldNames),
          filePathsJson: JSON.stringify(filePaths),
          fileNamesJson: JSON.stringify(fileNames),
          fileContentTypesJson: JSON.stringify(fileContentTypes),
          caBundlePath: tlsState.caBundlePath,
          certPath: tlsState.certPath,
          keyPath: tlsState.keyPath,
          certType: tlsState.certType,
          keyPassword: tlsState.keyPassword,
          connectTimeoutMs: httpOptions.connectTimeout ?? 0,
          readTimeoutMs: httpOptions.readTimeout ?? 0,
        },
        (progressInfo: NativeMultipartUploadProgressInfo) => {
          this.postMultipartProgress(progressInfo);
        }
      );
      this.currentNativeMultipartRequestId = operation.requestId;
      this.lastNativeMultipartResponse = await operation.completion;
      return TaskStatus.complete;
    } catch (failure) {
      const uploadFailure = failure as NativeMultipartUploadFailure;
      if (this.cancelRequested || TaskWorker.workerShareableData?.canceledTaskIds.has(taskId)) {
        return TaskStatus.canceled;
      }
      if (this.wifiLost || uploadFailure.code === 'UPLOAD_WIFI_LOST') {
        return TaskStatus.enqueued;
      }
      const message = uploadFailure.message ?? `${failure}`;
      this.taskException = new TaskException(ExceptionType.general, undefined, message);
      return TaskStatus.failed;
    } finally {
      this.currentNativeMultipartRequestId = undefined;
    }
  }

  private async processBinaryUpload(
    httpOptions: http.HttpRequestOptions,
    header: Record<string, string>
  ): Promise<TaskStatus> {
    if (!this.task) {
      return TaskStatus.failed;
    }
    const filePath = this.task.filePath(this.applicationContext!);
    let stat: fs.Stat;
    try {
      stat = fs.statSync(filePath);
    } catch (_e) {
      this.taskException = new TaskException(
        ExceptionType.fileSystem,
        undefined,
        `File to upload does not exist: ${filePath}`
      );
      return TaskStatus.failed;
    }
    if (!stat.isFile()) {
      this.taskException = new TaskException(
        ExceptionType.fileSystem,
        undefined,
        `File to upload is not a regular file: ${filePath}`
      );
      return TaskStatus.failed;
    }
    if (stat.size <= 0) {
      this.taskException = new TaskException(
        ExceptionType.fileSystem,
        undefined,
        `File ${filePath} has 0 length`
      );
      return TaskStatus.failed;
    }
    this.expectedFileSize = stat.size;

    let resolvedMimeType = (this.task.mimeType && this.task.mimeType.length > 0)
      ? this.task.mimeType
      : 'application/octet-stream';
    const headers = this.cloneHeaderMap(header);
    headers.set('Content-Type', resolvedMimeType);
    const taskContentDisposition =
      this.task.headers.get('Content-Disposition') ?? this.task.headers.get('content-disposition');
    if (taskContentDisposition !== '') {
      headers.set(
        'Content-Disposition',
        taskContentDisposition ?? (`attachment; filename="${this.task.filename}"`)
      );
    }
    headers.set('Content-Length', `${stat.size}`);
    const method =
      this.task.httpRequestMethod === 'PUT'
        ? http.RequestMethod.PUT
        : http.RequestMethod.POST;

    let body: ArrayBuffer;
    try {
      const file = fs.openSync(filePath, fs.OpenMode.READ_ONLY);
      const buffer = new ArrayBuffer(stat.size);
      fs.readSync(file.fd, buffer);
      fs.closeSync(file);
      body = buffer;
    } catch (err) {
      const message = (err as BusinessError)?.message ?? `${err}`;
      this.taskException = new TaskException(ExceptionType.fileSystem, undefined, message);
      return TaskStatus.failed;
    }

    const options: http.HttpRequestOptions = httpOptions;
    options.method = method;
    options.header = this.toHeaderRecord(headers);
    options.expectDataType = http.HttpDataType.STRING;
    options.extraData = body;
    // Log all headers for debugging
    this.logHeaderMap('binary header', headers);
    const request = http.createHttp();
    currentRequest = request;
    workerPort.postMessage({
      command: 'progressUpdate',
      progress: 0.0,
      expectedFileSize: stat.size,
      taskJson: TaskWorker.taskToJsonString(this.task),
      downloadSpeed: -1,
      timeRemaining: -1000,
    });
    request.on('dataSendProgress', (info: http.DataSendProgressInfo) => {
      const sent = info.sendSize ?? 0;
      const total = info.totalSize ?? stat.size;
      if (total <= 0) {
        return;
      }
      const progressValue = Math.min(1.0, sent / total);
      const progressPct = Math.round(progressValue * 100);
      const now = Date.now();
      const pctDelta = this.lastProgressPct >= 0 ? Math.abs(progressPct - this.lastProgressPct) : 100;
      const timeDelta = now - this.lastProgressTime;
      if (pctDelta < UploadTaskWorker.progressPctThreshold &&
        timeDelta < UploadTaskWorker.progressTimeMsThreshold) {
        return;
      }
      this.lastProgressPct = progressPct;
      this.lastProgressTime = now;
      workerPort.postMessage({
        command: 'progressUpdate',
        progress: progressValue,
        expectedFileSize: total,
        taskJson: TaskWorker.taskToJsonString(this.task!),
        downloadSpeed: -1,
        timeRemaining: -1000,
      });
    });

    try {
      const resp: http.HttpResponse = await request.request(this.task.url, options);
      this.lastUploadResponse = resp;
      return TaskStatus.complete;
    } catch (err) {
      if (this.cancelRequested) {
        return TaskStatus.canceled;
      }
      const message = (err as BusinessError)?.message ?? `${err}`;
      this.taskException = new TaskException(ExceptionType.general, undefined, message);
      return TaskStatus.failed;
    }
  }
}

type WorkerParamValue = string | number | boolean | sendableContextManager.SendableContext;

const workerPort: ThreadWorkerGlobalScope = worker.workerPort;

workerPort.onmessage = async (event: MessageEvents) => {
  let workercommand = event.data as WorkerCommand;

  let command = workercommand.command;
  if (command === 'cancelWork') {
    activeUploadWorker?.cancelCurrentUpload();
    return;
  }
  if (command === 'wifiLost') {
    activeUploadWorker?.onWifiLost();
    return;
  }
  console.error(UploadTaskWorker.UploadTaskWorkerTag, `UploadTaskWorker: received message with command=${command}`);
  let sendableAppContext = workercommand.sendableAppContext;
  let taskWorkerData = workercommand.taskWorkerData;
  let workerShareableData = workercommand.workerShareableData;
  if (!workerShareableData) {
    return;
  }
  TaskWorker.workerShareableData = workerShareableData;

  const appContext = sendableContextManager.convertToApplicationContext(sendableAppContext);
  if (!appContext) {
    console.error(UploadTaskWorker.UploadTaskWorkerTag, 'UploadTaskWorker requires a valid application context');
    return;
  }
  switch (command) {
    case 'startWork': {
      let worker = new UploadTaskWorker(appContext, taskWorkerData);
      let taskJson = taskWorkerData.get(TaskWorkerKey.keyTask) as string | undefined;
      if (!taskJson) {
        console.error(UploadTaskWorker.UploadTaskWorkerTag, 'UploadTaskWorker requires a task payload');
        return;
      }
      worker.task = Task.fromPlain(JSON.parse(taskJson) as Task);
      worker.notificationConfigJsonString = taskWorkerData.get(TaskWorkerKey.keyNotificationConfig) as string | undefined;
      worker.notificationConfig = worker.notificationConfigJsonString
        ? (JSON.parse(worker.notificationConfigJsonString) as NotificationConfig)
        : undefined;

      const resumeDataPath = taskWorkerData.get(TaskWorkerKey.keyResumeDataData) as string | undefined;
      const requiredStartByte = taskWorkerData.get(TaskWorkerKey.keyStartByte) as number | undefined;
      const resumeETag = taskWorkerData.get(TaskWorkerKey.keyETag) as string | undefined;
      if (resumeDataPath !== undefined && requiredStartByte !== undefined) {
        worker.isResume = true;
        worker.taskCanResume = true;
      }
      worker.tempFilePath = resumeDataPath ?? '';
      worker.requiredStartByte = requiredStartByte ?? 0;
      worker.eTag = resumeETag;
      const prefOptions: preferences.Options = { name: 'DEFAULT' };
      worker.prefs = preferences.getPreferencesSync(appContext, prefOptions);

      workerPort.postMessage({
        command: 'statusUpdate',
        status: TaskStatus.running,
        taskJson: TaskWorker.taskToJsonString(worker.task!),
      });

      let status = await worker.startDoTask();
      if (status === TaskStatus.enqueued) {
        workerPort.postMessage({ command: 'wifiDeferred' });
        return;
      }
      workerPort.postMessage({
        command: 'statusUpdate',
        status: status,
        taskJson: TaskWorker.taskToJsonString(worker.task!),
        exception: worker.taskException,
        responseBody: worker.responseBody,
        responseStatusCode: worker.responseStatusCode
      });
    }
      break;
    default:
      break;
  }
};

workerPort.onmessageerror = () => {
  console.error(UploadTaskWorker.UploadTaskWorkerTag, 'workerPort onmessageerror for UploadTaskWorker');
};

workerPort.onerror = (err: ErrorEvent) => {
  console.error(UploadTaskWorker.UploadTaskWorkerTag, 'workerPort onerror for UploadTaskWorker:', err.message);
  activeUploadWorker?.cancelCurrentUpload();
  try {
    currentRequest?.destroy();
  } catch (_) {
  }
};
