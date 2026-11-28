import 'package:flutter_test/flutter_test.dart';
import 'package:kiteon_client/kiteon_client.dart';
import 'package:kiteon_mobile/ui/task_home_model.dart';

ThreadSummary _thread(
  String id, {
  required String title,
  required String cwd,
  String status = 'idle',
  int updatedAt = 100,
}) =>
    ThreadSummary(
      threadId: id,
      title: title,
      cwd: cwd,
      activeSegmentId: 'seg_$id',
      activeEngineId: 'agy',
      status: status,
      latestSeq: 1,
      createdAt: updatedAt,
      updatedAt: updatedAt,
    );

void main() {
  test('normalizeWorkspaceKey and workspaceLabelForCwd handle Windows, UNC, internal slashes, and POSIX paths', () {
    expect(normalizeWorkspaceKey(r'c:\Projects\MyApp\'), equals('C:/projects/myapp'));
    expect(normalizeWorkspaceKey(r'C:\PROJECTS\\MyApp'), equals('C:/projects/myapp'));
    expect(normalizeWorkspaceKey(r'\\Server\Share\Repo\'), equals('//server/share/repo'));
    expect(normalizeWorkspaceKey('/workspace//kiteon///'), equals('/workspace/kiteon'));
    expect(normalizeWorkspaceKey(r'C:\'), equals('C:/'));

    expect(workspaceLabelForCwd(r'C:\Projects\MyApp\'), equals('MyApp'));
    expect(workspaceLabelForCwd(r'\\Server\Share\Repo\'), equals('Repo'));
    expect(workspaceLabelForCwd('/workspace/api-gateway'), equals('api-gateway'));
    expect(workspaceLabelForCwd('/'), equals('/'));
    expect(workspaceLabelForCwd('   '), equals('Other Workspace'));
    expect(
      threadDisplayTitle(_thread('t_empty', title: '   ', cwd: '/workspace/kiteon')),
      equals('kiteon'),
    );
  });

  test('taskHomeTimeBucket classifies Today, Yesterday, This Week (ISO Mon-Sun), and Earlier across boundaries', () {
    // Thursday, 2026-04-16 14:30 local
    final thursday = DateTime(2026, 4, 16, 14, 30);
    expect(
      taskHomeTimeBucket(DateTime(2026, 4, 16, 0, 1).millisecondsSinceEpoch, now: thursday),
      equals(TaskHomeTimeBucket.today),
    );
    expect(
      taskHomeTimeBucket(DateTime(2026, 4, 15, 23, 59).millisecondsSinceEpoch, now: thursday),
      equals(TaskHomeTimeBucket.yesterday),
    );
    // Monday 2026-04-13 -> This Week
    expect(
      taskHomeTimeBucket(DateTime(2026, 4, 13, 8, 0).millisecondsSinceEpoch, now: thursday),
      equals(TaskHomeTimeBucket.thisWeek),
    );
    // Sunday 2026-04-12 -> Previous week -> Earlier
    expect(
      taskHomeTimeBucket(DateTime(2026, 4, 12, 23, 59).millisecondsSinceEpoch, now: thursday),
      equals(TaskHomeTimeBucket.earlier),
    );
    // Monday itself: Sunday is Yesterday (not This Week), Saturday is Earlier
    final monday = DateTime(2026, 4, 13, 10, 0);
    expect(
      taskHomeTimeBucket(DateTime(2026, 4, 12, 18, 0).millisecondsSinceEpoch, now: monday),
      equals(TaskHomeTimeBucket.yesterday),
    );
    expect(
      taskHomeTimeBucket(DateTime(2026, 4, 11, 18, 0).millisecondsSinceEpoch, now: monday),
      equals(TaskHomeTimeBucket.earlier),
    );
  });

  test('Recent mode groups into 4 collapsible calendar buckets with active-first sorting and progressive disclosure', () {
    // Thursday 2026-04-16 15:00
    final now = DateTime(2026, 4, 16, 15, 0);
    final todayBase = DateTime(2026, 4, 16, 12, 0).millisecondsSinceEpoch;
    final yesterdayTs = DateTime(2026, 4, 15, 18, 0).millisecondsSinceEpoch;
    final thisWeekBase = DateTime(2026, 4, 13, 10, 0).millisecondsSinceEpoch;
    final earlierTs = DateTime(2026, 4, 1, 9, 0).millisecondsSinceEpoch;

    final threads = [
      _thread('t_today_idle', title: 'Idle newer', cwd: '/ws/a', status: 'idle', updatedAt: todayBase + 5000),
      _thread('t_today_wait', title: 'Need approval', cwd: '/ws/b', status: 'waiting_permission', updatedAt: todayBase + 1000),
      _thread('t_today_run', title: 'Running build', cwd: '/ws/a', status: 'running', updatedAt: todayBase + 2000),
      _thread('t_yest', title: 'Yesterday task', cwd: '/ws/c', status: 'idle', updatedAt: yesterdayTs),
      for (var i = 1; i <= 7; i++)
        _thread('t_wk_$i', title: 'Week task $i', cwd: '/ws/w', status: 'idle', updatedAt: thisWeekBase + i * 1000),
      _thread('t_old', title: 'Old archive', cwd: '/ws/old', status: 'idle', updatedAt: earlierTs),
    ];

    final items = buildTaskHomeItems(
      threads: threads,
      mode: TaskHomeMode.recent,
      otherWorkspaceLabel: 'Other',
      todayLabel: 'Today',
      yesterdayLabel: 'Yesterday',
      thisWeekLabel: 'This Week',
      earlierLabel: 'Earlier',
      now: now,
    );

    // Today shows all items with running -> waiting_permission -> idle order
    final todayHeader = items.firstWhere((i) => i.key == 'group:recent:today');
    expect(todayHeader.running, equals(1));
    expect(todayHeader.waiting, equals(1));
    expect(todayHeader.count, equals(3));

    final keys = items.map((i) => i.key).toList();
    expect(keys.sublist(0, 6), equals([
      'group:recent:today',
      'thread:t_today_run',
      'thread:t_today_wait',
      'thread:t_today_idle',
      'group:recent:yesterday',
      'thread:t_yest',
    ]));

    // This Week defaults to 5 visible + more row for remaining 2
    expect(keys.contains('group:recent:this_week'), isTrue);
    expect(items.any((i) => i.key == 'more:recent:this_week' && i.count == 2), isTrue);
    expect(keys.contains('group:recent:earlier'), isTrue);
    expect(keys.contains('thread:t_old'), isTrue);

    // Collapsing Today hides its rows
    final collapsed = buildTaskHomeItems(
      threads: threads,
      mode: TaskHomeMode.recent,
      otherWorkspaceLabel: 'Other',
      todayLabel: 'Today',
      yesterdayLabel: 'Yesterday',
      thisWeekLabel: 'This Week',
      earlierLabel: 'Earlier',
      collapsedGroups: const {'recent:today'},
      now: now,
    );
    expect(collapsed.any((i) => i.key == 'thread:t_today_run'), isFalse);
    expect(collapsed.any((i) => i.key == 'thread:t_yest'), isTrue);

    // Multi-word AND search matches across title + cwd and auto-expands collapsed groups
    final searched = buildTaskHomeItems(
      threads: threads,
      mode: TaskHomeMode.recent,
      otherWorkspaceLabel: 'Other',
      todayLabel: 'Today',
      yesterdayLabel: 'Yesterday',
      thisWeekLabel: 'This Week',
      earlierLabel: 'Earlier',
      collapsedGroups: const {'recent:today'},
      query: 'running ws/a',
      now: now,
    );
    expect(
      searched.where((i) => i.kind == TaskHomeItemKind.thread).map((i) => i.thread!.threadId),
      equals(['t_today_run']),
    );
  });

  test('Workspace mode groups by normalized cwd, counts active states, collapses, and truncates with 3-item progressive disclosure', () {
    final threads = [
      for (var i = 1; i <= 7; i++)
        _thread(
          'a_$i',
          title: 'Task A$i',
          cwd: i.isEven ? r'C:\Projects\AppA\' : 'c:/Projects/AppA',
          status: i == 1 ? 'running' : 'idle',
          updatedAt: 100 + i,
        ),
      _thread('b_1', title: 'Task B1', cwd: '/srv/app-b', status: 'waiting_permission', updatedAt: 50),
    ];

    final grouped = buildTaskHomeItems(
      threads: threads,
      mode: TaskHomeMode.workspaces,
      otherWorkspaceLabel: 'Other',
      todayLabel: 'Today',
      yesterdayLabel: 'Yesterday',
      thisWeekLabel: 'This Week',
      earlierLabel: 'Earlier',
    );

    // Group A (7 items -> 3 shown by default + more row for 4 remaining)
    final wsA = grouped.firstWhere((i) => i.key == 'ws:C:/projects/appa');
    expect(wsA.title, equals('AppA'));
    expect(wsA.count, equals(7));
    expect(wsA.running, equals(1));
    expect(grouped.any((i) => i.key == 'more:C:/projects/appa' && i.count == 4), isTrue);

    // Collapsing Group A hides its threads and more row
    final collapsed = buildTaskHomeItems(
      threads: threads,
      mode: TaskHomeMode.workspaces,
      otherWorkspaceLabel: 'Other',
      todayLabel: 'Today',
      yesterdayLabel: 'Yesterday',
      thisWeekLabel: 'This Week',
      earlierLabel: 'Earlier',
      collapsedGroups: const {'ws:C:/projects/appa'},
    );
    expect(collapsed.any((i) => i.key == 'thread:a_7'), isFalse);
    expect(collapsed.any((i) => i.key == 'thread:b_1'), isTrue);

    // Search query filters across title and workspace path and auto-expands matches
    final searched = buildTaskHomeItems(
      threads: threads,
      mode: TaskHomeMode.workspaces,
      otherWorkspaceLabel: 'Other',
      todayLabel: 'Today',
      yesterdayLabel: 'Yesterday',
      thisWeekLabel: 'This Week',
      earlierLabel: 'Earlier',
      collapsedGroups: const {'ws:C:/projects/appa'},
      query: 'Task A1',
    );
    expect(searched.where((i) => i.kind == TaskHomeItemKind.thread).map((i) => i.thread!.threadId), equals(['a_1']));
  });
}
