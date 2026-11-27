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

  test('Recent mode surfaces active/waiting threads in top section ahead of idle threads', () {
    final items = buildTaskHomeItems(
      threads: [
        _thread('t_idle_new', title: 'Idle newer', cwd: '/ws/a', status: 'idle', updatedAt: 500),
        _thread('t_wait', title: 'Need approval', cwd: '/ws/b', status: 'waiting_permission', updatedAt: 200),
        _thread('t_run', title: 'Running build', cwd: '/ws/a', status: 'running', updatedAt: 300),
      ],
      mode: TaskHomeMode.recent,
      activeSectionLabel: 'Active',
      recentSectionLabel: 'Recent',
      otherWorkspaceLabel: 'Other',
    );

    expect(items.map((i) => i.key).toList(), equals([
      'section:active',
      'thread:t_run',
      'thread:t_wait',
      'section:recent',
      'thread:t_idle_new',
    ]));
  });

  test('Workspace mode groups by normalized cwd, counts active states, collapses, and truncates with more row', () {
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
      activeSectionLabel: 'Active',
      recentSectionLabel: 'Recent',
      otherWorkspaceLabel: 'Other',
      defaultPerWorkspace: 5,
    );

    // Group A (7 items -> 5 shown + 1 more row, case-insensitive Windows grouping)
    final wsA = grouped.firstWhere((i) => i.key == 'ws:C:/projects/appa');
    expect(wsA.title, equals('AppA'));
    expect(wsA.count, equals(7));
    expect(wsA.running, equals(1));
    expect(grouped.any((i) => i.key == 'more:C:/projects/appa' && i.count == 2), isTrue);

    // Collapsing Group A hides its threads and more row
    final collapsed = buildTaskHomeItems(
      threads: threads,
      mode: TaskHomeMode.workspaces,
      activeSectionLabel: 'Active',
      recentSectionLabel: 'Recent',
      otherWorkspaceLabel: 'Other',
      collapsedWorkspaces: const {'C:/projects/appa'},
    );
    expect(collapsed.any((i) => i.key == 'thread:a_7'), isFalse);
    expect(collapsed.any((i) => i.key == 'thread:b_1'), isTrue);

    // Search query filters across title and workspace path and auto-expands matches
    final searched = buildTaskHomeItems(
      threads: threads,
      mode: TaskHomeMode.workspaces,
      activeSectionLabel: 'Active',
      recentSectionLabel: 'Recent',
      otherWorkspaceLabel: 'Other',
      collapsedWorkspaces: const {'C:/projects/appa'},
      query: 'Task A1',
    );
    expect(searched.where((i) => i.kind == TaskHomeItemKind.thread).map((i) => i.thread!.threadId), equals(['a_1']));
  });
}
