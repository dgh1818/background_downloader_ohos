import { common, sendableContextManager } from '@kit.AbilityKit';
import { collections, MessageEvents, ThreadWorkerGlobalScope, worker } from '@kit.ArkTS';
import { Task, TaskStatus } from '../../../../../../src/main/ets/components/plugin/Models';
import { TaskWorker } from '../../../../../../src/main/ets/components/plugin/TaskWorker';
import { NotificationConfig, NotificationService, UpdateNotificationWorkerMessage } from '../../../../../../src/main/ets/components/plugin/Notifications';
import BDPlugin from '../../../../../../src/main/ets/components/plugin/BDPlugin';

/**
 * Worker that updates the notification for a task, given a
 * NotificationConfig and a TaskStatus.
 *
 * Used to update a task notification initiated from the Dart side, when
 * no actual TaskWorker is active for the task, e.g. when failing for the
 * last time on retry.  We need a [TaskWorker] in order to call the
 * [NotificationService] to update the associated notification.
 *
 * Note this implementation is only valid for two situations:
 * - taskStatus is null -> deletes the notification
 * - taskStatus is TaskStatus.failed -> displays error notification if needed
 */
class UpdateNotificationWorker extends TaskWorker {
  constructor(applicationContext?: common.ApplicationContext,workerParams?:collections.Map<string, string | number>) {
    //constructor(applicationContext: common.ApplicationContext,workerParams: Map<string,ESObject>) {
    super(applicationContext,workerParams);

  }


}

const workerPort: ThreadWorkerGlobalScope = worker.workerPort;
workerPort.onmessage = async (event: MessageEvents) => {
  const message = event.data as UpdateNotificationWorkerMessage;
  console.error(BDPlugin.TAG, `UpdateNotificationWorker: received message with command=${message.command}`);
  if (message.command !== 'update') {
    return;
  }
  const messageId = message.messageId;
  let ackSent = false;
  const sendAck = () => {
    if (ackSent || messageId === undefined) {
      return;
    }
    ackSent = true;
    workerPort.postMessage({ messageId });
  };

  const sendableAppContext = message.sendableAppContext;
  const appContext =
    sendableAppContext !== undefined
      ? sendableContextManager.convertToApplicationContext(sendableAppContext)
      : undefined;
  if (appContext === undefined) {
    console.warn(BDPlugin.TAG, 'UpdateNotificationWorker running without ApplicationContext');
  }

  const workerInstance = new UpdateNotificationWorker(appContext);
  const parsedTask = JSON.parse(message.taskJson) as Task;
  workerInstance.task = Task.fromPlain(parsedTask as Task);
  workerInstance.notificationConfigJsonString = message.notificationConfigJson;
  workerInstance.notificationConfig = message.notificationConfigJson !== undefined
    ? (JSON.parse(message.notificationConfigJson) as NotificationConfig)
    : undefined;
  if (message.progress !== undefined) {
    workerInstance.notificationProgress = message.progress;
  }

  if (workerInstance.task === undefined) {
    console.error(BDPlugin.TAG, 'UpdateNotificationWorker received an invalid task payload');
    sendAck();
    return;
  }

  if (message.taskStatusOrdinal === undefined) {
    await NotificationService.cancelNotification(workerInstance.task.taskId);
    sendAck();
    return;
  }
  try {
    const taskStatus = message.taskStatusOrdinal as TaskStatus;
    await NotificationService.updateNotification(workerInstance, taskStatus);
  } finally {
    sendAck();
  }
};
