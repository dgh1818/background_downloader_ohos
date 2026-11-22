import {
  FlutterPlugin,
  FlutterPluginBinding,
  MethodCall,
  MethodCallHandler,
  MethodChannel,
  MethodResult,
  StandardMethodCodec,
  AbilityAware,
  AbilityPluginBinding,
  FlutterLoader,
  PluginRegistry,
  FlutterEngine,
  BinaryMessenger
} from "@ohos/flutter_ohos";
import {
  Ability,
  abilityAccessCtrl,
  common,
  ErrorCode,
  PermissionRequestResult,
  Permissions,
  sendableContextManager,
  StartOptions,
  UIAbility,
  Want,
  wantConstant
} from "@kit.AbilityKit";
import { hash } from '@kit.CoreFileKit';
import { BusinessError } from '@ohos.base';
import {
  ArkTSUtils,
  ArrayList,
  collections,
  ErrorEvent,
  List,
  MessageEvents,
  taskpool,
  uri,
  url,
  worker
} from "@kit.ArkTS";
import { fileUri, fileIo as fs } from '@kit.CoreFileKit';
import dataPreferences from '@ohos.data.preferences'
import { photoAccessHelper } from "@kit.MediaLibraryKit";
import { dataSharePredicates, preferences } from "@kit.ArkData";
import { connection } from "@kit.NetworkKit";

import { EnqueueItem, HoldingQueue } from './HoldingQueue'
import { NotificationService } from './Notifications'
import { ResumeData, Task, RequireWiFi, TaskStatus, TaskException } from "./Models";
import { getTaskMap, putTaskMap, TaskWorker, TaskWorkerKey } from "./TaskWorker";
import { allocateMultipartRequestId, cancelNativeMultipartUpload, isMultipartRequestActive }
  from "./NativeMultipartUploadBridge";
import { methodEnqueueAll_task } from "./methodEnqueueAll_task";

@Sendable
export class WorkerShareableData {
  constructor(

    // requireWifi?: boolean | undefined,
    // triggerUpdateDelay?: number | undefined,
    // triggerMaxDelay?: number | undefined,
  ) {


    // this.requireWifi = requireWifi;
    // this.triggerUpdateDelay = triggerUpdateDelay;
    // this.triggerMaxDelay = triggerMaxDelay;
  }

  public haveLoggedProxyMessage: boolean = false;
  public remainingBytesToDownload: collections.Map<string, number> = new collections.Map<string, number>();
  public pausedTaskIds: collections.Set<string> = new collections.Set<string>();
  public tasksToReEnqueue: collections.Set<Task> = new collections.Set<Task>();
  public localResumeData: collections.Map<string, ResumeData> = new collections.Map<string, ResumeData>()
  public notificationConfigJsonStrings: collections.Map<string, string> = new collections.Map<string, string>();
  public canceledTaskIds: collections.Set<string> = new collections.Set<string>()
  public cancelUpdateSentForTaskId: collections.Map<string, number> = new collections.Map<string, number>();
  public tempFilePathByTaskId: collections.Map<string, string> = new collections.Map<string, string>();
  public lock: ArkTSUtils.locks.AsyncLock = new ArkTSUtils.locks.AsyncLock();

  public async withLock(action: () => void | Promise<void>): Promise<void> {
    await this.lock.lockAsync(action);
  }

  public command: string = "";
  // public requireWifi?: boolean = false;
  // public triggerUpdateDelay?: number = 5000;
  // public triggerMaxDelay?: number = 50000;
}

@Sendable
export class WorkerCommand {
  constructor(
    command: string,
    sendableAppContext: sendableContextManager.SendableContext,
    taskWorkerData: collections.Map<string, number | string | boolean | undefined | ResumeData>,
    workerShareableData: WorkerShareableData,
    // requireWifi?: boolean | undefined,
    // triggerUpdateDelay?: number | undefined,
    // triggerMaxDelay?: number | undefined,
  ) {
    this.command = command;
    this.sendableAppContext = sendableAppContext;
    this.taskWorkerData = taskWorkerData;
    this.workerShareableData = workerShareableData;

    // this.requireWifi = requireWifi;
    // this.triggerUpdateDelay = triggerUpdateDelay;
    // this.triggerMaxDelay = triggerMaxDelay;
  }

  public command: string;
  public sendableAppContext: sendableContextManager.SendableContext;
  public taskWorkerData: collections.Map<string, number | string | boolean | undefined | ResumeData>
  public workerShareableData: WorkerShareableData;
}

interface RunningWorker {
  thread: worker.ThreadWorker;
  wifiNetId: number;
  requestId?: number;
  wifiLost: boolean;
}

export default class BDPlugin implements FlutterPlugin, MethodCallHandler, AbilityAware {
  public static readonly TAG = "BackgroundDownloader"
  public static readonly keyTasksMap = "com.bbflight.background_downloader.taskMap.v2"
  public static readonly keyResumeDataMap = "com.bbflight.background_downloader.resumeDataMap.v2"
  public static readonly keyStatusUpdateMap = "com.bbflight.background_downloader.statusUpdateMap.v2"
  public static readonly keyProgressUpdateMap = "com.bbflight.background_downloader.progressUpdateMap.v2"
  public static readonly keyRequireWiFi =
    "com.bbflight.background_downloader.requireWifi"
  public static readonly keyCallbackDispatcherRawHandle =
    "com.bbflight.background_downloader.callbackDispatcherRawHandle"
  public static readonly keyConfigForegroundFileSize =
    "com.bbflight.background_downloader.config.foregroundFileSize"
  public static readonly keyConfigProxyAddress = "com.bbflight.background_downloader.config.proxyAddress"
  public static readonly keyConfigProxyPort = "com.bbflight.background_downloader.config.proxyPort"
  public static readonly keyConfigRequestTimeout =
    "com.bbflight.background_downloader.config.requestTimeout"
  public static readonly keyConfigCheckAvailableSpace =
    "com.bbflight.background_downloader.config.checkAvailableSpace"
  public static readonly keyConfigSkipExistingFiles = "com.bbflight.background_downloader.config.skipExistingFiles"
  public static readonly keyConfigUseCacheDir = "com.bbflight.background_downloader.config.useCacheDir"
  public static readonly keyConfigUseExternalStorage =
    "com.bbflight.background_downloader.config.useExternalStorage"
  //@SuppressLint("StaticFieldLeak")
  public static notificationButtonText = new Map<string, string>()
  // for localization
  public static firstBackgroundChannel?: MethodChannel;
  private static attachedBackgroundChannels = new Set<MethodChannel>();
  private static resumedBackgroundChannels = new Set<MethodChannel>();
  public static bgChannelByTaskId = new Map<string, MethodChannel>()
  public static flutterEngineByTaskId = new Map<string, FlutterEngine>();
  // Avoid touching the enum at module eval time.
  public static requireWifi: RequireWiFi = 0 as RequireWiFi;
  public static workerShareableData: WorkerShareableData = new WorkerShareableData();
  private static runningWorkers = new Map<string, RunningWorker>();
  private static taskLock = new ArkTSUtils.locks.AsyncLock();
  private static wifiConnection?: connection.NetConnection;
  private static restoredWifiUploads = false;
  private static readonly keyWifiUploads = "com.bbflight.background_downloader.wifiUploads";
  private static readonly keyCanceledTaskInstances = "com.bbflight.background_downloader.canceledTaskInstances";
  // <taskId, timeMillis>
  // <taskId>, acts as flag
  //public static parallelDownloadTaskWorkers = new Map<string, ParallelDownloadTaskWorker>() //Was a HashMap
  // for when WiFi requirement changes
  // by taskId
  public static forceFailPostOnBackgroundChannel = false
  public static prefsLock = new ArkTSUtils.locks.AsyncLock()
  // <taskId, size>

  public static holdingQueue?: HoldingQueue
  private static holdingQueueConfigured = false;
  public static latestPluginInstance?: BDPlugin;
  public workCommand?:WorkerCommand;

  static defaultWifiNetId(): number {
    try {
      const network = connection.getDefaultNetSync();
      if (network.netId === 0) {
        return 0;
      }
      const capabilities = connection.getNetCapabilitiesSync(network);
      const bearers = capabilities.bearerTypes;
      if (bearers.includes(connection.NetBearType.BEARER_WIFI) &&
        !bearers.includes(connection.NetBearType.BEARER_CELLULAR) &&
        !bearers.includes(connection.NetBearType.BEARER_VPN) &&
        capabilities.networkCap?.includes(connection.NetCap.NET_CAPABILITY_NOT_VPN)) {
        // The system default handle excludes VPNs. Check connected networks separately.
        const networks = connection.getAllNetsSync();
        if (networks.some((net) => net.netId === network.netId) &&
          !networks.some((net) => net.netId !== network.netId &&
            connection.getNetCapabilitiesSync(net).bearerTypes.includes(connection.NetBearType.BEARER_VPN))) {
          return network.netId;
        }
      }
    } catch (error) {
      console.warn(BDPlugin.TAG, `Could not query default Wi-Fi: ${error}`);
    }
    return 0;
  }

  private static monitorWifi(): void {
    if (BDPlugin.wifiConnection !== undefined) {
      return;
    }
    const update = (lostNetId: number = 0): void => {
      const wifiNetId = BDPlugin.defaultWifiNetId();
      BDPlugin.runningWorkers.forEach((running) => {
        if (running.wifiNetId !== 0 && !running.wifiLost &&
          (running.wifiNetId === lostNetId || running.wifiNetId !== wifiNetId)) {
          running.wifiLost = true;
          try {
            running.thread.postMessage({ command: "wifiLost" });
          } catch (error) {
            console.warn(BDPlugin.TAG, `Could not send wifiLost: ${error}`);
          }
        }
      });
      BDPlugin.holdingQueue?.advanceQueue();
    };
    try {
      const listener = connection.createNetConnection();
      listener.on("netAvailable", () => update());
      listener.on("netCapabilitiesChange", () => update());
      listener.on("netLost", (network: connection.NetHandle) => update(network.netId));
      listener.on("netUnavailable", () => update());
      BDPlugin.wifiConnection = listener;
      listener.register((error) => {
        if (error) {
          BDPlugin.wifiConnection = undefined;
          console.warn(BDPlugin.TAG, `Could not monitor Wi-Fi: ${error.code}`);
        } else {
          update();
        }
      });
    } catch (error) {
      BDPlugin.wifiConnection = undefined;
      console.warn(BDPlugin.TAG, `Could not monitor Wi-Fi: ${error}`);
    }
  }

  private static async restoreWifiUploads(prefs: preferences.Preferences, context: common.ApplicationContext,
    channel?: MethodChannel): Promise<void> {
    if (BDPlugin.restoredWifiUploads) {
      return;
    }
    const uploads = BDPlugin.getWifiUploads(prefs);
    const tasks = getTaskMap(prefs);
    const canceled = BDPlugin.getCanceledTaskInstances(prefs);
    for (const id of Object.keys(uploads)) {
      const task = tasks.get(id);
      if (task !== undefined && BDPlugin.isMultipartUpload(task) &&
        !BDPlugin.isTaskActive(id) && !BDPlugin.workerShareableData.canceledTaskIds.has(id) &&
        canceled[BDPlugin.taskInstanceKey(task)] !== true) {
        const item = new EnqueueItem(context, task, uploads[id] || undefined);
        item.requiresWiFi = true;
        if (channel !== undefined && BDPlugin.attachedBackgroundChannels.has(channel) &&
          !BDPlugin.bgChannelByTaskId.has(id)) {
          BDPlugin.bgChannelByTaskId.set(id, channel);
        }
        BDPlugin.monitorWifi();
        BDPlugin.holdingQueue = BDPlugin.holdingQueue ?? new HoldingQueue();
        await BDPlugin.holdingQueue.add(item);
      }
    }
    BDPlugin.restoredWifiUploads = true;
  }

  static async doEnqueue(
    context: common.ApplicationContext,
    task: Task,
    notificationConfigJsonString?: string,
    resumeData?: ResumeData,
    channel?: MethodChannel
  ): Promise<boolean> {
    return BDPlugin.taskLock.lockAsync<boolean>(async () => {
      if (!BDPlugin.sendableAppContext || !BDPlugin.resolveWorkerPath(task.taskType) || !decodeURIComponent(task.url)) {
        return false;
      }
      const prefs = preferences.getPreferencesSync(context, { name: "DEFAULT" });
      if (BDPlugin.getCanceledTaskInstances(prefs)[BDPlugin.taskInstanceKey(task)] === true) {
        return false;
      }
      await BDPlugin.restoreWifiUploads(prefs, context);
      if (BDPlugin.isTaskActive(task.taskId)) {
        return !BDPlugin.workerShareableData.canceledTaskIds.has(task.taskId);
      }
      const item = new EnqueueItem(context, task, notificationConfigJsonString, resumeData);
      item.requiresWiFi = BDPlugin.isMultipartUpload(task) && BDPlugin.taskRequiresWifi(task);
      await BDPlugin.workerShareableData.withLock(() => {
        BDPlugin.workerShareableData.canceledTaskIds.delete(task.taskId);
        BDPlugin.workerShareableData.cancelUpdateSentForTaskId.delete(task.taskId);
        if (notificationConfigJsonString !== undefined) {
          BDPlugin.workerShareableData.notificationConfigJsonStrings.set(task.taskId, notificationConfigJsonString);
        }
      });
      await BDPlugin.prefsLock.lockAsync(() => {
        const tasks = getTaskMap(prefs);
        tasks.set(task.taskId, task);
        putTaskMap(prefs, tasks);
        if (item.requiresWiFi) {
          const uploads = BDPlugin.getWifiUploads(prefs);
          uploads[task.taskId] = notificationConfigJsonString ?? "";
          prefs.putSync(BDPlugin.keyWifiUploads, JSON.stringify(uploads));
        }
        prefs.flushSync();
      });
      if (channel !== undefined && BDPlugin.attachedBackgroundChannels.has(channel)) {
        BDPlugin.bgChannelByTaskId.set(task.taskId, channel);
      }
      await TaskWorker.processStatusUpdate(task, TaskStatus.enqueued, prefs, context);
      if (item.requiresWiFi) {
        BDPlugin.monitorWifi();
        BDPlugin.holdingQueue = BDPlugin.holdingQueue ?? new HoldingQueue();
      }
      if (BDPlugin.holdingQueue !== undefined && (item.requiresWiFi || BDPlugin.holdingQueueConfigured)) {
        await BDPlugin.holdingQueue.add(item);
        return true;
      }
      NotificationService.registerEnqueue(item, true);
      try {
        BDPlugin.startWorker(item, 0);
        return true;
      } catch (error) {
        console.error(BDPlugin.TAG, `Unable to start task ${task.taskId}: ${error}`);
        await TaskWorker.processStatusUpdate(task, TaskStatus.failed, prefs, context);
        return true;
      }
    });
  }

  static async startQueuedTask(item: EnqueueItem): Promise<void> {
    await BDPlugin.taskLock.lockAsync(async () => {
      const queue = BDPlugin.holdingQueue;
      if (!queue?.hostByTaskId.has(item.task.taskId) || BDPlugin.workerShareableData.canceledTaskIds.has(item.task.taskId)) {
        return;
      }
      if (item.requiresWiFi) {
        BDPlugin.monitorWifi();
      }
      const wifiNetId = item.requiresWiFi ? BDPlugin.defaultWifiNetId() : 0;
      if (item.requiresWiFi && wifiNetId === 0) {
        await queue.reEnqueue(item);
        return;
      }
      try {
        BDPlugin.startWorker(item, wifiNetId);
      } catch (error) {
        console.error(BDPlugin.TAG, `Unable to start task ${item.task.taskId}: ${error}`);
        const prefs = preferences.getPreferencesSync(item.context, { name: "DEFAULT" });
        await TaskWorker.processStatusUpdate(item.task, TaskStatus.failed, prefs, item.context);
      }
    });
  }

  private static startWorker(item: EnqueueItem, wifiNetId: number): void {
    const task = item.task;
    const taskId = task.taskId;
    const taskWorkerData = new collections.Map<string, number | string | boolean | undefined | ResumeData>();
    taskWorkerData.set(TaskWorkerKey.keyTask, TaskWorker.taskToJsonString(task));
    taskWorkerData.set(TaskWorkerKey.keyNotificationConfig, item.notificationConfigJsonString);
    taskWorkerData.set(TaskWorkerKey.keyResumeDataData, item.resumeData?.data);
    taskWorkerData.set(TaskWorkerKey.keyStartByte, item.resumeData?.requiredStartByte);
    taskWorkerData.set(TaskWorkerKey.keyETag, item.resumeData?.eTag);
    const requestId = BDPlugin.isMultipartUpload(task) ? allocateMultipartRequestId() : undefined;
    taskWorkerData.set(TaskWorkerKey.keyRequestId, requestId);
    taskWorkerData.set(TaskWorkerKey.keyWifiNetId, wifiNetId);
    const workCommand = new WorkerCommand("startWork", BDPlugin.sendableAppContext!, taskWorkerData,
      BDPlugin.workerShareableData);
    const taskWorker = new worker.ThreadWorker(BDPlugin.resolveWorkerPath(task.taskType)!);
    const running: RunningWorker = { thread: taskWorker, wifiNetId, requestId, wifiLost: false };
    BDPlugin.runningWorkers.set(taskId, running);
    if (item.notificationConfigJsonString !== undefined) {
      BDPlugin.workerShareableData.notificationConfigJsonStrings.set(taskId, item.notificationConfigJsonString);
    }
    taskWorker.onerror = (err: ErrorEvent) => {
      console.error(BDPlugin.TAG, err.message);
      if (item.requiresWiFi && BDPlugin.runningWorkers.get(taskId) === running) {
        taskWorker.terminate();
      }
    };
    taskWorker.onexit = async () => {
      if (BDPlugin.runningWorkers.get(taskId) !== running) {
        return;
      }
      if (requestId !== undefined) {
        cancelNativeMultipartUpload(requestId);
        while (isMultipartRequestActive(requestId)) {
          await new Promise<void>((resolve) => setTimeout(resolve, 250));
        }
      }
      await BDPlugin.taskLock.lockAsync(async () => {
        if (BDPlugin.runningWorkers.get(taskId) === running) {
          BDPlugin.runningWorkers.delete(taskId);
          BDPlugin.cleanupTempFileForTask(taskId);
          const prefs = preferences.getPreferencesSync(item.context, { name: "DEFAULT" });
          await TaskWorker.processStatusUpdate(task, TaskStatus.failed, prefs, item.context);
        }
      });
    };

    taskWorker.onmessage = async (event: MessageEvents) => {
      const data = event.data as Record<string, ESObject>;
      const command = data["command"] as string | undefined;
      if (!command || BDPlugin.runningWorkers.get(taskId) !== running) {
        return;
      }
      try {
        const prefs = preferences.getPreferencesSync(item.context, { name: "DEFAULT" });
        switch (command) {
          case "progressUpdate": {
            if (!running.wifiLost && !BDPlugin.workerShareableData.canceledTaskIds.has(taskId)) {
              await TaskWorker.processProgressUpdate(task, data["progress"] as number, prefs,
                (data["expectedFileSize"] as number) ?? -1, (data["downloadSpeed"] as number) ?? -1,
                (data["timeRemaining"] as number) ?? -1000);
            }
            break;
          }
          case "statusUpdate":
          case "wifiDeferred": {
            await BDPlugin.taskLock.lockAsync(async () => {
              if (BDPlugin.runningWorkers.get(taskId) !== running) {
                return;
              }
              const canceled = BDPlugin.workerShareableData.canceledTaskIds.has(taskId);
              if (command === "wifiDeferred" && item.requiresWiFi) {
                BDPlugin.terminateWorkerForTask(taskId);
                await TaskWorker.processStatusUpdate(task,
                  canceled ? TaskStatus.canceled : TaskStatus.enqueued, prefs, item.context);
                if (!canceled) {
                  await BDPlugin.holdingQueue?.reEnqueue(item);
                }
                return;
              }
              const status = data["status"] as TaskStatus;
              const taskJson = data["taskJson"] as string;
              const taskFromMsg = Task.fromPlain(JSON.parse(taskJson) as Task);
              if (BDPlugin.shouldTerminateWorker(status)) {
                BDPlugin.terminateWorkerForTask(taskId);
              } else if (canceled) {
                return;
              }
              await TaskWorker.processStatusUpdate(taskFromMsg, status, prefs, item.context,
                data["exception"] as TaskException | undefined, data["responseBody"] as string | undefined,
                undefined, data["responseStatusCode"] as number | undefined);
            });
            break;
          }
          case "reEnqueue": {
            if (!task.isDownloadTask()) {
              break;
            }
            const taskJson = data["taskJson"] as string;
            const taskFromMsg = Task.fromPlain(JSON.parse(taskJson) as Task);
            const resumeDataObj = data["resumeData"] as ResumeData | undefined;
            const resumeData = resumeDataObj === undefined ? undefined : new ResumeData({
              task: taskFromMsg,
              data: resumeDataObj.data,
              requiredStartByte: resumeDataObj.requiredStartByte,
              eTag: resumeDataObj.eTag
            });
            await BDPlugin.taskLock.lockAsync(async () => {
              if (BDPlugin.runningWorkers.get(taskId) === running &&
                !BDPlugin.workerShareableData.canceledTaskIds.has(taskId)) {
                BDPlugin.terminateWorkerForTask(taskId);
                try {
                  BDPlugin.startWorker(new EnqueueItem(item.context, taskFromMsg,
                    data["notificationConfigJsonString"] as string | undefined, resumeData), 0);
                } catch (error) {
                  await TaskWorker.processStatusUpdate(taskFromMsg, TaskStatus.failed, prefs, item.context);
                }
              }
            });
            break;
          }
          default:
            console.error(BDPlugin.TAG, `Unknown worker command ${command}`);
            break;
        }
      } catch (error) {
        console.error(BDPlugin.TAG, `Error handling worker message ${command}: ${error}`);
      }
    };
    try {
      taskWorker.postMessageWithSharedSendable(workCommand);
    } catch (error) {
      BDPlugin.terminateWorkerForTask(taskId);
      throw new Error(error instanceof Error ? error.message : `${error}`);
    }
  }

  public static applicationContext?: common.ApplicationContext;
  public static sendableAppContext?: sendableContextManager.SendableContext;
  private prefs?: dataPreferences.Preferences;
  private channel?: MethodChannel
  static backgroundChannel?: MethodChannel
  private engineBackgroundChannel?: MethodChannel;
  //private applicationContext?: common.ApplicationContext;
  // scope?: CoroutineScope
  private binaryMessenger?: BinaryMessenger
  private activity?: Ability;

  onAttachedToEngine(binding: FlutterPluginBinding): void {
    console.error("attach to engine");
    BDPlugin.setApplicationContext(binding.getApplicationContext().getApplicationContext());


    this.binaryMessenger = binding.getBinaryMessenger()
    this.engineBackgroundChannel =
      new MethodChannel(binding.getBinaryMessenger(), "com.bbflight.background_downloader.background");
    BDPlugin.attachedBackgroundChannels.add(this.engineBackgroundChannel);
    BDPlugin.backgroundChannel = this.engineBackgroundChannel;
    if (BDPlugin.firstBackgroundChannel == undefined) {
      BDPlugin.firstBackgroundChannel = BDPlugin.backgroundChannel;
    }
    this.channel = new MethodChannel(binding.getBinaryMessenger(), "com.bbflight.background_downloader")
    this.channel?.setMethodCallHandler(this)
    let uriUtilsChannel = new MethodChannel(
      binding.getBinaryMessenger(),
      "com.bbflight.background_downloader.uriutils"
    )

    // let allWorkInfos: workScheduler.WorkInfo[];
    //
    // workScheduler.obtainAllWorks().then((allWorkInfos: workScheduler.WorkInfo[]) => {
    //   if (allWorkInfos.length == 0) {
    //     BDPlugin.prefsLock.lockAsync(() => {
    //       prefs.deleteSync(BDPlugin.keyTasksMap);
    //       prefs.flushSync();
    //     })
    //   }
    // });
    //

  }

  onDetachedFromEngine(binding: FlutterPluginBinding): void {
    this.channel?.setMethodCallHandler(undefined);
    this.channel = undefined;

    if (this.engineBackgroundChannel !== undefined) {
      BDPlugin.attachedBackgroundChannels.delete(this.engineBackgroundChannel);
      BDPlugin.resumedBackgroundChannels.delete(this.engineBackgroundChannel);
      BDPlugin.rebindDetachedTaskChannels(Array.from(BDPlugin.resumedBackgroundChannels)[0],
        this.engineBackgroundChannel);
    }
    if (BDPlugin.firstBackgroundChannel === this.engineBackgroundChannel) {
      BDPlugin.firstBackgroundChannel = Array.from(BDPlugin.attachedBackgroundChannels)[0];
    }
    if (BDPlugin.backgroundChannel === this.engineBackgroundChannel) {
      BDPlugin.backgroundChannel = BDPlugin.firstBackgroundChannel;
    }
    this.engineBackgroundChannel = undefined;
    this.binaryMessenger = undefined;
  }


  async onMethodCall(call: MethodCall, result: MethodResult): Promise<void> {

    console.error('BDPLUGIN' + call.method);
    switch (call.method) {
      case 'configForegroundFileSize':
        this.methodConfigForegroundFileSize(call, result);
        break;
      case 'configSkipExistingFiles':
        await this.methodConfigSkipExistingFiles(call, result);
        break;
      case 'configHoldingQueue':
        this.methodConfigHoldingQueue(call, result);
        break;
      case 'enqueue':
        this.methodEnqueue(call, result);
        break;
      case 'enqueueAll':
        this.methodEnqueueAll(call, result);
        break;
      case 'reset':
        this.methodReset(call, result);
        break;
      case 'cancelTasksWithIds':
        this.methodCancelTasksWithIds(call, result);
        break;
      case 'allTasks':
        this.methodAllTasks(call, result);
        break;


      case 'popResumeData':
        await this.popUndeliveredData(BDPlugin.keyResumeDataMap, result);
        break;
      case 'popStatusUpdates':
        if (this.engineBackgroundChannel !== undefined &&
          BDPlugin.attachedBackgroundChannels.has(this.engineBackgroundChannel)) {
          BDPlugin.resumedBackgroundChannels.add(this.engineBackgroundChannel);
          BDPlugin.rebindDetachedTaskChannels(this.engineBackgroundChannel);
        }
        await this.popUndeliveredData(BDPlugin.keyStatusUpdateMap, result);
        break;
      case 'popProgressUpdates':
        await this.popUndeliveredData(BDPlugin.keyProgressUpdateMap, result);
        // Dart calls this last when resuming with its callbacks registered.
        try {
          await BDPlugin.taskLock.lockAsync(async () => {
            const context = BDPlugin.applicationContext!;
            const prefs = preferences.getPreferencesSync(context, { name: "DEFAULT" });
            await BDPlugin.restoreWifiUploads(prefs, context, this.engineBackgroundChannel);
            await NotificationService.reconcileProgressNotifications(
              BDPlugin.unfinishedTaskIds(prefs, getTaskMap(prefs)),
              prefs.getSync(BDPlugin.keyTasksMap, "{}") as string,
              (taskId: string): boolean => BDPlugin.isTaskActive(taskId)
            );
          });
        } catch (error) {
          console.warn(BDPlugin.TAG, "Could not restore pending Wi-Fi uploads", error);
        }
        break;
      default:
        result.notImplemented();
        break;
    }
  }


  private async popUndeliveredData(key: string, result: MethodResult): Promise<void> {
    try {
      const prefs = preferences.getPreferencesSync(BDPlugin.applicationContext, { name: "DEFAULT" });
      const data = await BDPlugin.prefsLock.lockAsync<string>(() => {
        const stored = prefs.getSync(key, "{}") as string;
        prefs.deleteSync(key);
        prefs.flushSync();
        return stored;
      });
      result.success(data);
    } catch (error) {
      console.error(BDPlugin.TAG, `Could not read undelivered updates: ${error}`);
      result.success("{}");
    }
  }

  getUniqueClassName(): string {
    return "BDPlugin"
  }

  onAttachedToAbility(binding: AbilityPluginBinding) {
    BDPlugin.setApplicationContext(binding.getAbility().context.getApplicationContext());
  }

  private static setApplicationContext(context: common.ApplicationContext): void {
    if (BDPlugin.sendableAppContext === undefined) {
      BDPlugin.applicationContext = context;
      BDPlugin.sendableAppContext = sendableContextManager.convertFromContext(context);
      const prefs = preferences.getPreferencesSync(context, { name: "DEFAULT" });
      BDPlugin.requireWifi = prefs.getSync("keyRequireWiFi", 0) as RequireWiFi;
    }
  }

  onDetachedFromAbility() {

  }

  private async methodConfigSkipExistingFiles(call: MethodCall, result: MethodResult): Promise<void> {
    const threshold = call.args as number | null | undefined;
    if (threshold != null && (typeof threshold !== "number" || !Number.isSafeInteger(threshold))) {
      result.error("invalidArgument", "Expected an integer threshold in MiB", null);
      return;
    }
    try {
      await BDPlugin.prefsLock.lockAsync(() => {
        this.updateSharedPreferences(BDPlugin.keyConfigSkipExistingFiles, threshold ?? undefined);
      });
      result.success(null);
    } catch (error) {
      result.error("preferences", "Could not store the existing-file threshold", String(error));
    }
  }

  private methodConfigForegroundFileSize(call: MethodCall, result: MethodResult) {
    let fileSize = call.args as number;
    this.updateSharedPreferences(BDPlugin.keyConfigForegroundFileSize, fileSize);
    if (fileSize == 0) {
      console.error("Enabled foreground mode for all tasks");
    } else if (fileSize == -1) {
      console.error("Disabled foreground mode for all tasks");
    } else {
      console.error("Set foreground file size threshold to" + fileSize + "MB");
    }

    result.success({});
  }

  /**
   * Helper function to update or delete the [value] in shared preferences under [key]
   *
   * If [value] is null, the [key] is deleted
   */
  private updateSharedPreferences(key: string, value?: number) {
    let options: preferences.Options = { name: 'DEFAULT' };
    let prefs = preferences.getPreferencesSync(BDPlugin.applicationContext, options);
    if (value != undefined) {
      prefs.putSync(key, value)
    } else {
      prefs.deleteSync(key);
    }

    prefs.flushSync();
    console.info(BDPlugin.TAG, "Setting preference key" + key + ":" + value)
  }

  /**
   * Enqueue one task
   */
  private async methodEnqueue(call: MethodCall, result: MethodResult) {
    const applicationContext = BDPlugin.applicationContext;
    if (applicationContext === undefined) {
      result.success(false);
      return;
    }

    const args = call.args as Array<string | number | null | undefined>;
    const taskJsonString = args[0] as string | undefined;
    if (!taskJsonString) {
      result.success(false);
      return;
    }

    let task: Task;
    try {
      task = Task.fromPlain(JSON.parse(taskJsonString) as Task);
    } catch (e) {
      console.error(BDPlugin.TAG, `Could not decode task: ${e}`);
      result.success(false);
      return;
    }

    const notificationConfigJsonString = (args[1] as string | null | undefined) ?? undefined;
    let resumeData: ResumeData | undefined = undefined;
    if (args.length >= 5) {
      const resumeDataString = (args[2] as string | null | undefined) ?? "";
      const requiredStartByte = (args[3] as number | null | undefined) ?? 0;
      const eTag = (args[4] as string | null | undefined) ?? undefined;
      resumeData = new ResumeData({
        task: task,
        data: resumeDataString,
        requiredStartByte: requiredStartByte,
        eTag: eTag,
      });
    }

    try {
      result.success(await BDPlugin.doEnqueue(applicationContext, task, notificationConfigJsonString, resumeData,
        this.engineBackgroundChannel));
    } catch (error) {
      console.error(BDPlugin.TAG, `Could not enqueue ${task.taskId}: ${error}`);
      result.success(false);
    }
  }

  private methodConfigHoldingQueue(call: MethodCall, result: MethodResult) {
    const args = call.args as Array<number>;
    BDPlugin.holdingQueueConfigured = args.length !== 0;
    if (args.length === 0 && !BDPlugin.holdingQueue?.enqueuedTaskIds.length) {
      BDPlugin.holdingQueue = undefined;
    } else {
      BDPlugin.holdingQueue = BDPlugin.holdingQueue ?? new HoldingQueue();
      BDPlugin.holdingQueue.maxConcurrent = args[0] ?? (1 << 20);
      BDPlugin.holdingQueue.maxConcurrentByHost = args[1] ?? (1 << 20);
      BDPlugin.holdingQueue.maxConcurrentByGroup = args[2] ?? (1 << 20);
      BDPlugin.holdingQueue.advanceQueue();
    }
    result.success({});
  }

  private async methodCancelTasksWithIds(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      await BDPlugin.cancelTasks(call.args as string[]);
      result.success(true);
    } catch (error) {
      console.error(BDPlugin.TAG, `Could not cancel tasks: ${error}`);
      result.success(false);
    }
  }

  private async methodReset(call: MethodCall, result: MethodResult): Promise<void> {
    try {
      result.success(await BDPlugin.cancelTasks(undefined, call.args as string));
    } catch (error) {
      console.error(BDPlugin.TAG, `Could not reset task group: ${error}`);
      result.success(0);
    }
  }

  private static async cancelTasks(taskIds?: string[], group?: string): Promise<number> {
    return BDPlugin.taskLock.lockAsync<number>(async () => {
      const context = BDPlugin.applicationContext!;
      const prefs = preferences.getPreferencesSync(context, { name: "DEFAULT" });
      const tasks = getTaskMap(prefs);
      const activeIds = BDPlugin.unfinishedTaskIds(prefs, tasks);
      const toCancel: Task[] = [];
      for (const id of activeIds) {
        const task = tasks.get(id);
        if (task && (taskIds === undefined || taskIds.includes(id)) && (group === undefined || task.group === group) &&
          !BDPlugin.workerShareableData.canceledTaskIds.has(id)) {
          toCancel.push(task);
        }
      }
      if (toCancel.length === 0) {
        return 0;
      }
      // A killed worker may never report canceled. Reject a later enqueue of that same task instance.
      await BDPlugin.prefsLock.lockAsync(() => {
        const canceled = BDPlugin.getCanceledTaskInstances(prefs);
        const uploads = BDPlugin.getWifiUploads(prefs);
        for (const task of toCancel) {
          canceled[BDPlugin.taskInstanceKey(task)] = true;
          uploads[task.taskId] = undefined;
        }
        prefs.putSync(BDPlugin.keyCanceledTaskInstances, JSON.stringify(canceled));
        prefs.putSync(BDPlugin.keyWifiUploads, JSON.stringify(uploads));
        prefs.flushSync();
      });
      await BDPlugin.workerShareableData.withLock(() => {
        toCancel.forEach((task) => BDPlugin.workerShareableData.canceledTaskIds.add(task.taskId));
      });
      for (const task of toCancel) {
        const id = task.taskId;
        const running = BDPlugin.runningWorkers.get(id);
        if (running !== undefined) {
          try {
            running.thread.postMessage({ command: "cancelWork" });
          } catch (error) {
            console.warn(BDPlugin.TAG, `Could not send cancelWork to ${id}: ${error}`);
          }
        }
        if (running?.requestId !== undefined) {
          cancelNativeMultipartUpload(running.requestId);
        }
        if (running?.requestId === undefined) {
          BDPlugin.terminateWorkerForTask(id);
          BDPlugin.cleanupTempFileForTask(id);
          await TaskWorker.processStatusUpdate(task, TaskStatus.canceled, prefs, context);
        }
      }
      return toCancel.length;
    });
  }

  private static taskInstanceKey(task: Task): string {
    return JSON.stringify([task.taskId, task.group, task.creationTime.toString()]);
  }

  private static getCanceledTaskInstances(prefs: preferences.Preferences): Record<string, boolean> {
    return JSON.parse(prefs.getSync(BDPlugin.keyCanceledTaskInstances, "{}") as string) as Record<string, boolean>;
  }

  private static getWifiUploads(prefs: preferences.Preferences): Record<string, string | undefined> {
    return JSON.parse(prefs.getSync(BDPlugin.keyWifiUploads, "{}") as string) as Record<string, string | undefined>;
  }

  private static unfinishedTaskIds(prefs: preferences.Preferences, tasks: Map<string, Task>): Set<string> {
    const ids = new Set<string>(BDPlugin.holdingQueue?.enqueuedTaskIds ?? []);
    BDPlugin.runningWorkers.forEach((_running, id) => ids.add(id));
    for (const id of Object.keys(BDPlugin.getWifiUploads(prefs))) {
      const task = tasks.get(id);
      if (task !== undefined && BDPlugin.isMultipartUpload(task)) {
        ids.add(id);
      }
    }
    return ids;
  }

  static removeWifiUpload(prefs: preferences.Preferences, taskId: string): boolean {
    const uploads = BDPlugin.getWifiUploads(prefs);
    if (uploads[taskId] === undefined) {
      return false;
    }
    uploads[taskId] = undefined;
    prefs.putSync(BDPlugin.keyWifiUploads, JSON.stringify(uploads));
    return true;
  }

  static isTaskActive(taskId: string): boolean {
    return BDPlugin.runningWorkers.has(taskId) || BDPlugin.holdingQueue?.enqueuedTaskIds.includes(taskId) === true;
  }

  private static rebindDetachedTaskChannels(channel?: MethodChannel, previousOwner?: MethodChannel): void {
    if (channel === undefined || !BDPlugin.attachedBackgroundChannels.has(channel)) {
      return;
    }
    BDPlugin.bgChannelByTaskId.forEach((owner, id) => {
      if ((previousOwner === undefined || owner === previousOwner) &&
        !BDPlugin.attachedBackgroundChannels.has(owner) && BDPlugin.isTaskActive(id)) {
        BDPlugin.bgChannelByTaskId.set(id, channel);
      }
    });
  }

  static methodbackgroundChannel(
    plugin: BDPlugin | undefined = undefined,
    taskId: string = "bgd_non_existent_id"
  ): MethodChannel | undefined {
    const taskChannel = BDPlugin.bgChannelByTaskId.get(taskId);
    if (taskChannel !== undefined) {
      return BDPlugin.attachedBackgroundChannels.has(taskChannel) ? taskChannel : undefined;
    }
    return plugin?.engineBackgroundChannel
      ?? BDPlugin.backgroundChannel
      ?? BDPlugin.firstBackgroundChannel;
  }

  static taskRequiresWifi(task: Task): boolean {
    return (BDPlugin.requireWifi == RequireWiFi.forAllTasks ||
      (BDPlugin.requireWifi == RequireWiFi.asSetByTask && task.requiresWiFi))
  }

  private static isMultipartUpload(task: Task): boolean {
    return task.isUploadTask() && task.post?.toLowerCase() !== "binary";
  }

  private static resolveWorkerPath(taskType: string): string | undefined {
    switch (taskType) {
      case "ParallelDownloadTask":
        return "../../../../../background_downloader/src/main/ets/components/Plugin/ParallelDownloadTaskWorker.ets";
      case "DownloadTask":
      case "UriDownloadTask":
        return "../../../../../background_downloader/src/main/ets/components/Plugin/DownloadTaskWorker.ets";
      case "UploadTask":
      case "UriUploadTask":
      case "MultiUploadTask":
        return "../../../../../background_downloader/src/main/ets/components/Plugin/UploadTaskWorker.ets";
      case "DataTask":
        return "../../../../../background_downloader/src/main/ets/components/Plugin/DataTaskWorker.ets";
      default:
        return undefined;
    }
  }

  private static shouldTerminateWorker(status: TaskStatus): boolean {
    return status === TaskStatus.complete ||
      status === TaskStatus.failed ||
      status === TaskStatus.notFound ||
      status === TaskStatus.canceled ||
      status === TaskStatus.paused;
  }

  private static terminateWorkerForTask(taskId: string): void {
    const worker = BDPlugin.runningWorkers.get(taskId);
    if (!worker) {
      return;
    }
    BDPlugin.runningWorkers.delete(taskId);
    try {
      worker.thread.terminate();
    } catch (_) {
    }
  }

  private static cleanupTempFileForTask(taskId: string) {
    const paths = BDPlugin.workerShareableData.tempFilePathByTaskId;
    const tempPath = paths.get(taskId);
    if (tempPath) {
      try {
        fs.unlinkSync(tempPath);
        console.info(BDPlugin.TAG, `Deleted temp file ${tempPath} for task ${taskId}`);
      } catch (_e) {
      }
      paths.delete(taskId);
    }
  }


  /**
   * Enqueue a WorkManager task based on the provided parameters
   */
  //   private doEnqueue(
  //   context: common.ApplicationContext,
  //   task: Task,
  //   notificationConfigJsonString: String,
  //   resumeData: ResumeData?,
  //   initialDelayMillis: Long = 0,
  //   plugin: BDPlugin? = null
  //   ): Boolean {
  //   Log.i(TAG, "Enqueuing task with id ${task.taskId}")
  //   // store backgroundChannel to be used by this task
  //   val bgChannel = backgroundChannel(plugin)
  //   if (bgChannel != null) {
  //   bgChannelByTaskId[task.taskId] = bgChannel
  // } else {
  //   Log.w(TAG, "Could not find backgroundChannel for taskId ${task.taskId}")
  // }
  // holdingQueue?.hostByTaskId?.set(
  //   task.taskId,
  //   task.host()
  // ) // store host if we have a HoldingQueue
  // canceledTaskIds.remove(task.taskId) // reset flag
  // cancelUpdateSentForTaskId.remove(task.taskId) // reset flag
  // val dataBuilder = Data.Builder().putString(TaskWorker.keyTask, taskToJsonString(task))
  // if (notificationConfigJsonString != null) {
  //   dataBuilder.putString(
  //     TaskWorker.keyNotificationConfig,
  //     notificationConfigJsonString
  //   )
  //   notificationConfigJsonStrings[task.taskId] = notificationConfigJsonString
  // }
  // if (resumeData != null) {
  //   dataBuilder.putString(TaskWorker.keyResumeDataData, resumeData.data)
  //     .putLong(TaskWorker.keyStartByte, resumeData.requiredStartByte)
  //     .putString(TaskWorker.keyETag, resumeData.eTag)
  // }
  // val data = dataBuilder.build()
  // val taskRequiresWifi = taskRequiresWifi(task)
  // if (taskRequiresWifi) {
  //   taskIdsRequiringWiFi.add(task.taskId)
  // }
  // val constraints = Constraints.Builder().setRequiredNetworkType(
  //   if (taskRequiresWifi) NetworkType.UNMETERED else NetworkType.CONNECTED
  // ).build()
  // val requestBuilder = when (task.taskType) {
  //   "ParallelDownloadTask" -> OneTimeWorkRequestBuilder<ParallelDownloadTaskWorker>()
  //   "DownloadTask" -> OneTimeWorkRequestBuilder<DownloadTaskWorker>()
  //   "UriDownloadTask" -> OneTimeWorkRequestBuilder<DownloadTaskWorker>()
  //   "UploadTask" -> OneTimeWorkRequestBuilder<UploadTaskWorker>()
  //   "UriUploadTask" -> OneTimeWorkRequestBuilder<UploadTaskWorker>()
  //   "MultiUploadTask" -> OneTimeWorkRequestBuilder<UploadTaskWorker>()
  //   "DataTask" -> OneTimeWorkRequestBuilder<DataTaskWorker>()
  //   else -> {
  //     Log.w(TAG, "Unknown taskType: ${task.taskType}")
  //     return false
  //   }
  // }
  // requestBuilder.setInputData(data)
  //   .setConstraints(constraints).addTag(TAG).addTag("taskId=${task.taskId}")
  //   .addTag("group=${task.group}")
  // if (initialDelayMillis != 0L) {
  //   requestBuilder.setInitialDelay(initialDelayMillis, TimeUnit.MILLISECONDS)
  // }
  // if (task.priority < 5 && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
  //   requestBuilder.setExpedited(policy = OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
  // }
  // val workManager = WorkManager.getInstance(context)
  // val operation = workManager.enqueue(requestBuilder.build())
  // try {
  //   withContext(Dispatchers.IO) {
  //     operation.result.get()
  //   }
  //   val prefs = PreferenceManager.getDefaultSharedPreferences(context)
  //   if (initialDelayMillis != 0L) {
  //     delay(min(100L, initialDelayMillis))
  //   }
  //   if (holdingQueue?.enqueuedTaskIds?.contains(task.taskId) != true)
  //     processStatusUpdate(task, TaskStatus.enqueued, prefs, context = context)
  // } catch (_: Throwable) {
  //   Log.w(
  //     TAG,
  //     "Unable to start background request for taskId ${task.taskId} in operation: $operation"
  //   )
  //   return false
  // }
  // // Register the enqueue with the NotificationService
  // NotificationService.registerEnqueue(
  //   EnqueueItem(
  //     context = context,
  //     task = task,
  //     notificationConfigJsonString = notificationConfigJsonString
  //   ), success = true
  // )
  // // store Task in persistent storage, as Json representation keyed by taskId
  // prefsLock.write {
  //   val prefs = PreferenceManager.getDefaultSharedPreferences(context)
  //   val tasksMap = getTaskMap(prefs)
  //   tasksMap[task.taskId] = task
  //   prefs.edit {
  //     putString(keyTasksMap, Json.encodeToString(tasksMap))
  //   }
  // }
  // return true
  // }

  private async methodEnqueueAll(call: MethodCall, result: MethodResult) {
    let args: Array<ESObject> = call.args as Array<ESObject>;
    let taskListJsonString = args[0] as string;
    let notificationConfigListJsonString = args[1] as string;

    console.error(BDPlugin.TAG, "notificationConfigListJsonString is " + notificationConfigListJsonString);

    BDPlugin.latestPluginInstance = this;

    let results = await methodEnqueueAll_task(taskListJsonString, notificationConfigListJsonString,
      this.engineBackgroundChannel);
    result.success(results);

    // const task = new taskpool.Task(
    //   methodEnqueueAll_task,
    //   taskListJsonString,
    //   notificationConfigListJsonString,
    //   BDPlugin.holdingQueue,
    //   BDPlugin.sendableAppContext
    // );
    // taskpool.execute(task)
    //   .then((results: object) => {
    //     result.success(results as Array<boolean>);
    //     console.info('execute methodEnqueueAll success');
    //   })
    //   .catch((e: BusinessError) => {
    //     console.error(`execute methodEnqueueAll error: ${e.message}`);
    //     result.success([]);
    //   });
  }

  /**
   * Returns JSON strings for all unfinished tasks, optionally filtered by group.
   */
  private async methodAllTasks(call: MethodCall, result: MethodResult) {
    const group = (call.args as string | null | undefined) ?? undefined;
    try {
      const tasksAsJson = await BDPlugin.taskLock.lockAsync<string[]>(() => {
        const context = BDPlugin.applicationContext!;
        const prefs = preferences.getPreferencesSync(context, { name: "DEFAULT" });
        const tasks = getTaskMap(prefs);
        const ids = BDPlugin.unfinishedTaskIds(prefs, tasks);
        const result: string[] = [];
        ids.forEach((id) => {
          const task = tasks.get(id);
          if (task !== undefined && (group === undefined || task.group === group)) {
            result.push(TaskWorker.taskToJsonString(task));
          }
        });
        return result;
      });
      result.success(tasksAsJson);
    } catch (error) {
      console.error(BDPlugin.TAG, `methodAllTasks failed: ${error}`);
      result.success([]);
    }
  }
}

//
// class TaskScope {
//   private tasks: Set<taskpool.Task>; // 保存 taskpool.Task 实例
//
//   constructor() {
//     this.tasks = new Set();
//   }
//
//   // 提交一个 taskpool 任务并返回一个 Promise
//   // fn 必须是一个 @Concurrent 标注的函数引用（或已注册到 TaskPool 的 worker 函数）
//   async launch(fn: Function, ...args: ESObject[]): Promise<ESObject> {
//     // 构造 task（TaskPool API 可能略有差异，请按平台替换）
//     const t = new taskpool.Task(fn, ...args);
//     this.tasks.add(t);
//
//     try {
//       const res = await taskpool.execute(t);
//       //const res = await t.execute();
//       // 任务完成后从集合中移除引用
//       this.tasks.delete(t);
//       return res;
//     } catch (err) {
//       taskpool.cancel(t)
//       this.tasks.delete(t);
//     }
//   }
//
//   // 取消一个正在执行的任务（如果 TaskPool 支持 cancel）
//   cancelTask(task: any): void {
//     try {
//       taskpool.cancel(task);
//     } catch (e) {
//       // ignore
//     } finally {
//       this.tasks.delete(task);
//     }
//   }
//
//   // 取消 scope 内的所有任务（类似 CoroutineScope.cancel()）
//   cancelAll(): void {
//     const snapshot = Array.from(this.tasks);
//     for (let i = 0; i < snapshot.length; i++) {
//       const t = snapshot[i];
//       try {
//         taskpool.cancel(t);
//       } catch (e) {
//         // 可能任务已完成或 API 不支持跨线程取消，忽略错误
//       }
//     }
//     this.tasks.clear();
//   }
//
//   // 是否还有未完成的任务
//   isActive(): boolean {
//     return this.tasks.size > 0;
//   }
// }
