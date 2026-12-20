/// No descriptor-constrained filesystem on the web.
abstract interface class InvestigationFiles {
  static InvestigationFiles? get instance => null;
  bool available(String path);
  List<String> skillFolders(String root, List<String> folder);
  String? read(String root, List<String> relative, int limit);
}
