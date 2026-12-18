import 'dart:io';

import 'package:bao_agent/bao_agent.dart';
import 'package:baocode/team_runtime/fixed_input_executor.dart';
import 'package:baocode/team_runtime/project_store.dart';

// Exit after the real HTTP response but before delivering it to settlement.
Future<void> main(List<String> args) async {
  final store = ProjectStore.open(File(args[0]), 'demo');
  final executor = FixedInputExecutor(
    store,
    ApiConfig(baseUrl: 'http://127.0.0.1:${int.parse(args[1])}'),
  );
  final reply = await executor.execute(
    store.ready().single,
    FixedInput(args[2], model: args[3], maxTokens: int.parse(args[4])),
  );
  if (reply != null) exit(77);
}
