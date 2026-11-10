import { MethodChannel } from '@ohos/flutter_ohos';
import { NotificationConfig } from './Notifications';
import { Task } from "./Models";
import BDPlugin from "./BDPlugin";

export async function methodEnqueueAll_task(
  taskListJsonString: string,
  notificationConfigListJsonString: string,
  channel?: MethodChannel,
): Promise<Array<boolean>> {
  console.error(BDPlugin.TAG + " enter methodEnqueueAll_task");

  let applicationContext = BDPlugin.applicationContext;
  const results: boolean[] = [];

  // parse tasks
  let tasksPlain: Task[] = [];
  try {
    tasksPlain = JSON.parse(taskListJsonString) as Task[];
  } catch (e) {
    console.error(BDPlugin.TAG + " failed to parse taskListJsonString: " + e);
    return results;
  }
  const entries = tasksPlain.entries();

  // parse notification configs
  let rawNotificationConfigs: Array<NotificationConfig | undefined> = [];
  try {
    rawNotificationConfigs = JSON.parse(notificationConfigListJsonString) as Array<NotificationConfig | undefined>;
  } catch (e) {
    console.error(BDPlugin.TAG + " failed to parse notificationConfigListJsonString: " + e);
  }


  for (const entry of entries) {
    if (!applicationContext) {
      results.push(false);
      continue;
    }

    const task = Task.fromPlain(entry[1] as Task);
    if (!task) {
      results.push(false);
      continue;
    }

    const notificationConfig = rawNotificationConfigs[entry[0]];
    const notificationConfigJsonString = notificationConfig
      ? JSON.stringify(notificationConfig)
      : undefined;

    let success = false;
    try {
      success = await BDPlugin.doEnqueue(applicationContext, task, notificationConfigJsonString, undefined, channel);
    } catch (e) {
      console.error(BDPlugin.TAG + ' Error processing task ' + task.taskId + ': ' + e);
      success = false;
    }

    results.push(success);
  }

  return results;
}
