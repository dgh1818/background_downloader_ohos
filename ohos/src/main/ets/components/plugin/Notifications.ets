import { EnqueueItem } from "./HoldingQueue";
import { common, sendableContextManager } from "@kit.AbilityKit";
import { TaskWorker } from "./TaskWorker";
import { ArkTSUtils, MessageEvents, worker } from "@kit.ArkTS";
//import { UpdateNotificationWorker } from "./UpdateNotificationWorker";
import { Task, TaskStatus } from "./Models";
import { notificationManager } from '@kit.NotificationKit';
import BDPlugin from "./BDPlugin";
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * Notification configuration object
 *
 * [running] is the notification used while the task is in progress
 * [complete] is the notification used when the task completed
 * [error] is the notification used when something went wrong,
 * including pause, failed and notFound status
 */
@Sendable
export class TaskNotification {
  title: string;
  body: string;

  constructor(title: string, body: string) {
    this.title = title;
    this.body = body;
  }

  toString(): string {
    return `Notification(title='${this.title}', body='${this.body}')`;
  }
}


@Sendable
export class NotificationConfig {
  running?: TaskNotification;
  complete?: TaskNotification;
  error?: TaskNotification;
  paused?: TaskNotification;
  canceled?: TaskNotification;
  progressBar: boolean;
  tapOpensFile: boolean;
  groupNotificationId: string;

  constructor(
    running?: TaskNotification,
    complete?: TaskNotification,
    error?: TaskNotification,
    paused?: TaskNotification,
    canceled?: TaskNotification,
    progressBar: boolean = false,
    tapOpensFile: boolean = false,
    groupNotificationId: string = ""
  ) {
    this.running = running;
    this.complete = complete;
    this.error = error;
    this.paused = paused;
    this.canceled = canceled;
    this.progressBar = progressBar;
    this.tapOpensFile = tapOpensFile;
    this.groupNotificationId = groupNotificationId;
  }

  toString(): string {
    return `NotificationConfig(running=${this.running}, complete=${this.complete}, error=${this.error}, paused=${this.paused}, progressBar=${this.progressBar}, tapOpensFile=${this.tapOpensFile}, groupNotificationId=${this.groupNotificationId})`;
  }
}

export enum NotificationType {
  running,
  complete,
  error,
  paused,
  canceled,
}

export interface UpdateNotificationWorkerMessage {
  command: string;
  taskJson: string;
  notificationConfigJson?: string;
  taskStatusOrdinal?: number;
  sendableAppContext?: sendableContextManager.SendableContext;
  progress?: number;
  messageId?: number;
}

interface NotificationAck {
  messageId?: number;
}

@Sendable
export class UpdateNotificationSendableMessage implements UpdateNotificationWorkerMessage {
  constructor(
    command: string,
    taskJson: string,
    notificationConfigJson?: string,
    taskStatusOrdinal?: number,
    sendableAppContext?: sendableContextManager.SendableContext,
    progress?: number,
    messageId?: number
  ) {
    this.command = command;
    this.taskJson = taskJson;
    this.notificationConfigJson = notificationConfigJson;
    this.taskStatusOrdinal = taskStatusOrdinal;
    this.sendableAppContext = sendableAppContext;
    this.progress = progress;
    this.messageId = messageId;
  }

  public command: string;
  public taskJson: string;
  public notificationConfigJson?: string;
  public taskStatusOrdinal?: number;
  public sendableAppContext?: sendableContextManager.SendableContext;
  public progress?: number;
  public messageId?: number;
}

const ACTIVE_LABEL_PREFIX = 'background_downloader:active:';
const RESULT_LABEL_PREFIX = 'background_downloader:result:';

export class NotificationService {
  private static updateNotificationWorker?: worker.ThreadWorker;
  private static pendingMessages: UpdateNotificationSendableMessage[] = [];
  private static processingPromise?: Promise<void>;
  private static pendingAckResolvers: Map<number, () => void> = new Map();
  private static nextMessageId = 1;
  private static lock: ArkTSUtils.locks.AsyncLock = new ArkTSUtils.locks.AsyncLock();

  static registerEnqueue(item: EnqueueItem, success: boolean): void {
    const notificationConfigJsonString = item.notificationConfigJsonString;
    if (notificationConfigJsonString === undefined) {
      return;
    }
    const notificationConfig = JSON.parse(notificationConfigJsonString) as NotificationConfig;
    const groupNotificationId = notificationConfig.groupNotificationId;
    //if (groupNotificationId.length !== 0) {
      //const serializedTask = new SendableTask(item.task);
    NotificationService.createUpdateNotificationWorker(
      TaskWorker.taskToJsonString(item.task),
      notificationConfigJsonString,
      success ? TaskStatus.enqueued : TaskStatus.failed
    );
    //}
  }

  static createUpdateNotificationWorker(
    taskJson: string,
    notificationConfigJson?: string,
    taskStatusOrdinal?: number,
    progress?: number
  ): Promise<void> {
    const messageId = NotificationService.nextMessageId++;
    const message = new UpdateNotificationSendableMessage(
      "update",
      taskJson,
      notificationConfigJson,
      taskStatusOrdinal,
      BDPlugin.sendableAppContext,
      progress,
      messageId
    );

    return NotificationService.withLock(async () => {
      NotificationService.pendingMessages.push(message);
      NotificationService.processPendingMessages();
    });
  }

  private static processPendingMessages(): Promise<void> | void {
    if (NotificationService.processingPromise !== undefined) {
      return NotificationService.processingPromise;
    }
    NotificationService.processingPromise = NotificationService.runMessageLoop();
    return NotificationService.processingPromise;
  }

  private static async runMessageLoop(): Promise<void> {
    while (true) {
      let message: UpdateNotificationSendableMessage | undefined;
      await NotificationService.withLock(() => {
        message = NotificationService.pendingMessages.shift();
        if (message === undefined) {
          NotificationService.processingPromise = undefined;
        }
      });
      if (message === undefined) {
        return;
      }
      try {
        await NotificationService.sendMessageToWorker(message);
      } catch (e) {
        const err = e as BusinessError;
        console.error(BDPlugin.TAG, `NotificationService.runMessageLoop: error=${err.code} ${err.message}`);
      }
    }
  }

  private static configureAckHandler(workerInstance: worker.ThreadWorker): void {
    if (workerInstance.onmessage) {
      return;
    }
    workerInstance.onmessage = async (event: MessageEvents) => {
      const data = event.data as NotificationAck;
      const messageId = data ? data.messageId : undefined;
      if (messageId === undefined) {
        return;
      }
      await NotificationService.withLock(() => {
        const resolver = NotificationService.pendingAckResolvers.get(messageId);
        if (resolver) {
          NotificationService.pendingAckResolvers.delete(messageId);
          resolver();
        }
      });
    };
  }

  private static waitForAck(messageId: number, timeoutMs = 1000): Promise<void> {
    return new Promise(async (resolve) => {
      const timeout = setTimeout(async () => {
        await NotificationService.withLock(() => {
          NotificationService.pendingAckResolvers.delete(messageId);
        });
        resolve();
      }, timeoutMs);
      await NotificationService.withLock(() => {
        NotificationService.pendingAckResolvers.set(messageId, () => {
          clearTimeout(timeout);
          resolve();
        });
      });
    });
  }

  private static async sendMessageToWorker(message: UpdateNotificationSendableMessage): Promise<void> {
    console.error(BDPlugin.TAG, `NotificationService.sendMessageToWorker: sending messageId=${message.messageId}`); 
    const workerInstance = NotificationService.ensureWorker();
    NotificationService.configureAckHandler(workerInstance);
    if (message.messageId === undefined) {
      message.messageId = NotificationService.nextMessageId++;
    }
    const ackPromise = NotificationService.waitForAck(message.messageId);
    workerInstance.postMessageWithSharedSendable(message);
    await ackPromise;
  }

  private static async withLock<T>(fn: () => T | Promise<T>): Promise<T> {
    return NotificationService.lock.lockAsync(fn);
  }

  private static shouldThrottle(taskJson: string, progress?: number): boolean {
    return false;
  }

  private static ensureWorker(): worker.ThreadWorker {
    if (NotificationService.updateNotificationWorker === undefined) {
      NotificationService.updateNotificationWorker =
        new worker.ThreadWorker("../../../../../background_downloader/src/main/ets/components/Plugin/UpdateNotificationWorker.ets");
    }
    return NotificationService.updateNotificationWorker;
  }

  static async updateNotification(taskWorker: TaskWorker, taskStatus: TaskStatus): Promise<void> {
    const task = taskWorker.task;
    if (task === undefined || task.taskId.length === 0) {
      return;
    }
    const config = taskWorker.notificationConfig;
    const type = NotificationService.notificationTypeForTaskStatus(taskStatus);
    const transient = type === NotificationType.running || type === NotificationType.paused;
    const template = config === undefined ? undefined : NotificationService.notificationTemplateForType(config, type);

    if (!transient || template == null) {
      await NotificationService.cancelOwnedNotification(task.taskId, true);
    }
    if (config === undefined || template == null) {
      if (!transient) {
        await NotificationService.cancelOwnedNotification(task.taskId, false);
      }
      return;
    }
    const progress = taskWorker.notificationProgress;
    const progressPct = progress >= 0 && progress <= 1 ? Math.round(progress * 100) : -1;
    const title = NotificationService.replaceTokens(template.title, task, progressPct);
    const body = NotificationService.replaceTokens(template.body, task, progressPct);
    const request: notificationManager.NotificationRequest = {
      id: NotificationService.notificationIdForTask(task.taskId),
      label: NotificationService.notificationLabel(task.taskId, transient),
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: { title: title, text: body }
      },
    };
    const group = config.groupNotificationId?.trim();
    if (group) {
      request.groupName = group;
    }
    if (type === NotificationType.running && config.progressBar && progressPct >= 0) {
      request.template = {
        name: "downloadTemplate",
        data: { title: title, fileName: task.filename, progressValue: progressPct }
      };
    }
    try {
      await notificationManager.publish(request);
    } catch (error) {
      console.warn(BDPlugin.TAG, `Could not publish plugin notification: ${error}`);
    }
  }

  private static replaceTokens(template: string, task: Task, progressPct: number): string {
    return template.replace(/\{(filename|displayname|metadata|progress|networkspeed|timeremaining)\}/gi,
      (match: string, name: string): string => {
        switch (name.toLowerCase()) {
          case 'filename': return task.filename;
          case 'displayname': return task.displayName;
          case 'metadata': return task.metaData;
          case 'progress': return progressPct >= 0 ? `${progressPct}%` : '';
          case 'networkspeed': return '-- MB/s';
          case 'timeremaining': return '--:--';
          default: return match;
        }
      });
  }

  // Called after task recovery. The caller supplies both persisted and live
  // task evidence; only plugin-owned progress cards are eligible for pruning.
  static async reconcileProgressNotifications(
    protectedTaskIds: Set<string>,
    tasksJson: string,
    isTaskActive: (taskId: string) => boolean
  ): Promise<void> {
    try {
      const parsed = JSON.parse(tasksJson) as Record<string, string>;
      if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
        return;
      }
      const persisted = new Set<string>(Object.keys(parsed));
      const activeNotifications = await notificationManager.getActiveNotifications();
      for (const notification of activeNotifications) {
        const label = notification.label;
        if (typeof label !== 'string' || !label.startsWith(ACTIVE_LABEL_PREFIX)) {
          continue;
        }
        const taskId = label.substring(ACTIVE_LABEL_PREFIX.length);
        if (taskId.length > 0 && notification.id === NotificationService.notificationIdForTask(taskId) &&
          !protectedTaskIds.has(taskId) && !persisted.has(taskId) && !isTaskActive(taskId)) {
          await NotificationService.cancelOwnedNotification(taskId, true);
        }
      }
    } catch (error) {
      console.warn(BDPlugin.TAG, `Could not reconcile plugin notifications: ${error}`);
    }
  }

  private static notificationTypeForTaskStatus(taskStatus: TaskStatus): NotificationType {
    switch (taskStatus) {
      case TaskStatus.enqueued:
      case TaskStatus.running:
        return NotificationType.running;
      case TaskStatus.complete:
        return NotificationType.complete;
      case TaskStatus.failed:
      case TaskStatus.notFound:
      case TaskStatus.waitingToRetry:
        return NotificationType.error;
      case TaskStatus.paused:
        return NotificationType.paused;
      case TaskStatus.canceled:
        return NotificationType.canceled;
      default:
        return NotificationType.running;
    }
  }

  private static notificationTemplateForType(
    config: NotificationConfig,
    notificationType: NotificationType
  ): TaskNotification | undefined {
    switch (notificationType) {
      case NotificationType.running:
        return config.running;
      case NotificationType.complete:
        return config.complete;
      case NotificationType.error:
        return config.error;
      case NotificationType.paused:
        return config.paused;
      case NotificationType.canceled:
        return config.canceled;
      default:
        return undefined;
    }
  }

  static async cancelNotification(taskId?: string): Promise<void> {
    if (taskId) {
      await NotificationService.cancelOwnedNotification(taskId, true);
      await NotificationService.cancelOwnedNotification(taskId, false);
    }
  }

  private static notificationLabel(taskId: string, transient: boolean): string {
    return (transient ? ACTIVE_LABEL_PREFIX : RESULT_LABEL_PREFIX) + taskId;
  }

  private static async cancelOwnedNotification(taskId: string, transient: boolean): Promise<void> {
    try {
      await notificationManager.cancel(
        NotificationService.notificationIdForTask(taskId),
        NotificationService.notificationLabel(taskId, transient)
      );
    } catch (error) {
      if ((error as BusinessError).code !== 1600007) {
        console.warn(BDPlugin.TAG, `Could not cancel plugin notification: ${error}`);
      }
    }
  }

  private static notificationIdForTask(taskId: string): number {
    let hashVal = 0;
    for (let i = 0; i < taskId.length; i++) {
      hashVal = ((hashVal << 5) - hashVal + taskId.charCodeAt(i)) | 0;
    }
    return Math.min(Math.abs(hashVal), 0x7fffffff);
  }
}
