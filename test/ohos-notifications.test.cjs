const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const test = require('node:test');
const ts = require(process.env.ARKTS_TYPESCRIPT || 'typescript');

const root = path.join(__dirname, '../ohos');
const source = fs.readFileSync(path.join(root, 'src/main/ets/components/plugin/Notifications.ets'), 'utf8');
const workerSource = fs.readFileSync(path.join(root,
  'background_downloader/src/main/ets/components/Plugin/UpdateNotificationWorker.ets'), 'utf8');
const options = {compilerOptions: {target: ts.ScriptTarget.ES2022, module: ts.ModuleKind.CommonJS}, reportDiagnostics: true};
const translated = ts.transpileModule(source, options);
assert.deepEqual(translated.diagnostics, []);
assert.deepEqual(ts.transpileModule(workerSource, options).diagnostics, []);
assert.match(workerSource, /await NotificationService\.updateNotification\(/);

const STATUS = {enqueued: 0, running: 1, complete: 2, notFound: 3, failed: 4, canceled: 5, waitingToRetry: 6, paused: 7};

function fixture() {
  const notices = new Map();
  const calls = [];
  const logs = [];
  const manager = {
    ContentType: {NOTIFICATION_CONTENT_BASIC_TEXT: 1},
    async getActiveNotifications() {return [...notices.values()];},
    async publish(notice) {
      calls.push(['publish', notice.label]);
      notices.set(notice.label, notice);
    },
    async cancel(id, label) {
      calls.push(['cancel', label]);
      if (notices.get(label)?.id === id) notices.delete(label);
    },
  };
  const exports = {};
  vm.runInNewContext(translated.outputText, {
    exports, Sendable: value => value,
    console: {warn: (...args) => logs.push(args)},
    require: module => ({
      '@kit.ArkTS': {ArkTSUtils: {locks: {AsyncLock: class {}}}},
      '@kit.NotificationKit': {notificationManager: manager},
      './Models': {TaskStatus: STATUS},
      './BDPlugin': {default: {TAG: 'test'}},
    })[module] ?? {},
  });
  const worker = {
    task: {taskId: 'test-id', filename: 'test.mp4', displayName: 'Test', metaData: '{}'},
    notificationProgress: 0.25,
    notificationConfig: {
      running: {title: 'Sending', body: '{filename} {progress}'},
      complete: {title: 'Sent', body: '{filename}'},
      progressBar: true, groupNotificationId: 'uploads',
    },
  };
  return {service: exports.NotificationService, notices, calls, manager, logs, worker};
}

test('progress respects its template and completion replaces the in-flight card with the configured result', async () => {
  const {service, notices, worker} = fixture();
  await service.updateNotification(worker, STATUS.running);
  const running = notices.get('background_downloader:active:test-id');
  assert.equal(running.groupName, 'uploads');
  assert.equal(running.template.data.progressValue, 25);
  assert.equal(running.content.normal.text, 'test.mp4 25%');
  await service.updateNotification(worker, STATUS.complete);
  assert.equal(notices.size, 1);
  const result = notices.get('background_downloader:result:test-id');
  assert.equal(result.content.normal.title, 'Sent');
  assert.equal(result.template, undefined);
});

test('cancellation and missing error template clear only plugin-owned cards', async () => {
  const {service, notices, worker} = fixture();
  const system = {id: service.notificationIdForTask('test-id'), label: 'system-transfer'};
  notices.set(system.label, system);
  worker.notificationConfig.progressBar = false;
  await service.updateNotification(worker, STATUS.running);
  assert.equal(notices.get('background_downloader:active:test-id').template, undefined);
  await service.updateNotification(worker, STATUS.failed);
  await service.updateNotification(worker, STATUS.running);
  await service.updateNotification(worker, STATUS.canceled);
  assert.deepEqual([...notices.keys()], ['system-transfer']);
});

test('notification tokens match case-insensitively without interpreting filename characters', async () => {
  const {service, notices, worker} = fixture();
  worker.task.filename = 'sample-$&-{metadata}.mp4';
  worker.task.displayName = 'Sample';
  worker.task.metaData = 'literal';
  worker.notificationConfig.running = {
    title: '{DISPLAYNAME}: {FileName}',
    body: '{metaData} {progress} {networkSpeed} {timeRemaining}',
  };
  await service.updateNotification(worker, STATUS.running);
  const display = notices.get('background_downloader:active:test-id').content.normal;
  assert.equal(display.title, 'Sample: sample-$&-{metadata}.mp4');
  assert.equal(display.text, 'literal 25% -- MB/s --:--');
});

test('startup sweep preserves live, persisted, mismatched and other-owner notices', async () => {
  const {service, notices, calls} = fixture();
  for (const id of ['orphan', 'live', 'waiting', 'persisted']) {
    const label = 'background_downloader:active:' + id;
    notices.set(label, {id: service.notificationIdForTask(id), label});
  }
  for (const label of ['background_downloader:result:orphan', 'system-transfer', undefined]) {
    notices.set(label, {id: service.notificationIdForTask('orphan'), label});
  }
  const mismatched = 'background_downloader:active:wrong';
  notices.set(mismatched, {id: 1, label: mismatched});
  await service.reconcileProgressNotifications(new Set(['waiting']), 'not json', () => false);
  assert.equal(calls.length, 0);
  await service.reconcileProgressNotifications(new Set(['waiting']), '{"persisted":"record"}', id => id === 'live');
  assert.deepEqual(calls, [['cancel', 'background_downloader:active:orphan']]);
});

test('async publish and cancel errors are caught', async () => {
  const {service, manager, logs, worker} = fixture();
  manager.publish = async () => {throw new Error('publish rejected');};
  manager.cancel = async () => {throw new Error('cancel rejected');};
  await service.updateNotification(worker, STATUS.complete);
  assert.equal(logs.length, 2);
});
