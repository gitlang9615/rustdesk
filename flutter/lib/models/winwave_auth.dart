// WinWave 认证登录与使用审计（对应 design/RustDesk-认证登录与使用审计-设计.md）
//
// 工程师版（kWinWaveAuthUrl 非空）：
//   - 登录闸门：FFI.start 前校验 token，未登录禁止发起远程控制
//   - 事件上报：connect_start / connect_end 上报认证服务（失败不阻断控制）
// 客户版（kWinWaveAuthUrl 为空）：本模块全部逻辑不生效。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:http/http.dart' as http;

import 'platform_model.dart';

const kWinWaveOptionToken = 'winwave-token';
const kWinWaveOptionUser = 'winwave-user';
const kWinWaveOptionExpires = 'winwave-token-expires';

class WinWaveAuth extends ChangeNotifier {
  WinWaveAuth._() {
    token = bind.mainGetLocalOption(key: kWinWaveOptionToken);
    user = bind.mainGetLocalOption(key: kWinWaveOptionUser);
    expiresAt = bind.mainGetLocalOption(key: kWinWaveOptionExpires);
    // token 本地记录已过期则视为未登录（服务端 verify 仍会最终把关）
    if (expiresAt.isNotEmpty &&
        DateTime.tryParse(expiresAt)?.isBefore(DateTime.now()) == true) {
      token = '';
    }
    bind.mainSetLocalOption(key: kWinWaveOptionToken, value: token);
  }

  static final WinWaveAuth instance = WinWaveAuth._();

  String token = '';
  String user = '';
  String expiresAt = '';
  bool loggingIn = false;

  // 已上报 connect_start、尚未上报 connect_end 的会话：sessionId -> peerId
  final Map<String, String> _openSessions = {};

  bool get enabled => kWinWaveAuthUrl.isNotEmpty;
  bool get loggedIn => token.isNotEmpty;

  /// 连接前闸门：未启用直接放行；已登录且服务端 verify 通过才放行。
  Future<bool> gate() async {
    if (!enabled) return true;
    if (token.isEmpty) return false;
    try {
      final r = await http
          .post(
            Uri.parse('$kWinWaveAuthUrl/api/verify'),
            headers: {'Content-Type': 'application/json'},
            body: '{"token":"$token"}',
          )
          .timeout(const Duration(seconds: 8));
      if (r.statusCode == 200) return true;
      if (r.statusCode == 401) {
        await _clearToken();
      }
      return false;
    } catch (e) {
      debugPrint('winwave auth verify error: $e');
      // 认证服务不可达：闸门不放行，避免客户端外泄后在断网环境下被冒用
      return false;
    }
  }

  /// 登录。返回空串表示成功，否则为错误提示文本。
  Future<String> login(String username, String password) async {
    if (loggingIn) return '正在登录，请稍候';
    if (username.isEmpty || password.isEmpty) return '请输入账号和密码';
    loggingIn = true;
    notifyListeners();
    try {
      final r = await http
          .post(
            Uri.parse('$kWinWaveAuthUrl/api/login'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'username': username, 'password': password}),
          )
          .timeout(const Duration(seconds: 10));
      if (r.statusCode == 200) {
        final data = jsonDecode(r.body) as Map<String, dynamic>;
        token = data['token'] as String? ?? '';
        user = data['username'] as String? ?? username;
        expiresAt = data['expires_at'] as String? ?? '';
        bind.mainSetLocalOption(key: kWinWaveOptionToken, value: token);
        bind.mainSetLocalOption(key: kWinWaveOptionUser, value: user);
        bind.mainSetLocalOption(key: kWinWaveOptionExpires, value: expiresAt);
        return '';
      }
      return r.statusCode == 401 ? '账号或密码错误' : '登录失败（HTTP ${r.statusCode}）';
    } catch (e) {
      debugPrint('winwave login error: $e');
      return '无法连接认证服务，请检查网络';
    } finally {
      loggingIn = false;
      notifyListeners();
    }
  }

  Future<void> logout() async {
    if (token.isNotEmpty) {
      try {
        await http
            .post(Uri.parse('$kWinWaveAuthUrl/api/logout'),
                headers: {'Content-Type': 'application/json'},
                body: '{"token":"$token"}')
            .timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    await _clearToken();
  }

  Future<void> _clearToken() async {
    token = '';
    user = '';
    expiresAt = '';
    bind.mainSetLocalOption(key: kWinWaveOptionToken, value: '');
    bind.mainSetLocalOption(key: kWinWaveOptionUser, value: '');
    bind.mainSetLocalOption(key: kWinWaveOptionExpires, value: '');
    notifyListeners();
  }

  /// 连接建立上报（fire-and-forget，失败不阻断控制）
  void reportStart(String sessionId, String peerId, String detail) {
    if (!enabled) return;
    _openSessions[sessionId] = peerId;
    _report({
      'action': 'connect_start',
      'target_id': peerId,
      'session_id': sessionId,
      'detail': detail,
    });
  }

  /// 连接断开上报（仅上报此前已 connect_start 的会话）
  void reportEnd(String sessionId) {
    if (!enabled) return;
    final peerId = _openSessions.remove(sessionId);
    if (peerId == null) return;
    _report({
      'action': 'connect_end',
      'session_id': sessionId,
      'target_id': peerId,
    });
  }

  Future<void> _report(Map<String, dynamic> body) async {
    if (token.isEmpty) return;
    try {
      await http
          .post(
            Uri.parse('$kWinWaveAuthUrl/api/events'),
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $token',
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 5));
    } catch (e) {
      // 上报失败不阻断控制（服务端有 hbbr 日志旁证兜底）
      debugPrint('winwave event report failed: $e');
    }
  }
}

/// 工程师版登录遮罩：未登录时覆盖主界面，登录成功后显示正常内容。
class WinWaveAuthGate extends StatelessWidget {
  final Widget child;
  const WinWaveAuthGate({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    final auth = WinWaveAuth.instance;
    if (!auth.enabled) return child;
    return ListenableBuilder(
      listenable: auth,
      builder: (context, _) {
        if (auth.loggedIn) return child;
        return const _LoginCard();
      },
    );
  }
}

/// 供设置页等入口复用的登录弹窗。登录成功返回 true，取消返回 null/false。
Future<bool?> showWinWaveLoginDialog(BuildContext context) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) => AlertDialog(
      title: const Text('WinWave Remote 工程师登录'),
      content: SizedBox(
        width: 340,
        child: WinWaveLoginForm(
          onSuccess: () => Navigator.of(dialogContext).pop(true),
        ),
      ),
    ),
  );
}

/// 登录表单（全屏闸门与设置页弹窗共用）。
/// onSuccess 在登录成功时回调，弹窗据此关闭自身。
class WinWaveLoginForm extends StatefulWidget {
  final VoidCallback? onSuccess;
  const WinWaveLoginForm({super.key, this.onSuccess});

  @override
  State<WinWaveLoginForm> createState() => _WinWaveLoginFormState();
}

class _WinWaveLoginFormState extends State<WinWaveLoginForm> {
  final _username = TextEditingController();
  final _password = TextEditingController();
  String _error = '';

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          controller: _username,
          decoration: const InputDecoration(
              labelText: '账号（与万纬工作平台一致）'),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _password,
          obscureText: true,
          onSubmitted: (_) => _doLogin(),
          decoration: const InputDecoration(labelText: '密码'),
        ),
        const SizedBox(height: 20),
        ListenableBuilder(
          listenable: WinWaveAuth.instance,
          builder: (context, _) => WinWaveAuth.instance.loggingIn
              ? const Center(
                  child: SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2)))
              : ElevatedButton(
                  onPressed: _doLogin, child: const Text('登录')),
        ),
        if (_error.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(_error,
                style: const TextStyle(color: Colors.red, fontSize: 13),
                textAlign: TextAlign.center),
          ),
      ],
    );
  }

  Future<void> _doLogin() async {
    final err = await WinWaveAuth.instance
        .login(_username.text.trim(), _password.text);
    if (!mounted) return;
    if (err.isEmpty) {
      widget.onSuccess?.call();
    } else {
      setState(() => _error = err);
    }
  }
}

/// 全屏登录卡片（主界面闸门）
class _LoginCard extends StatelessWidget {
  const _LoginCard();

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Theme.of(context).scaffoldBackgroundColor,
      alignment: Alignment.center,
      child: SizedBox(
        width: 360,
        child: Card(
          elevation: 4,
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: const [
                Text('WinWave Remote 工程师登录',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
                    textAlign: TextAlign.center),
                SizedBox(height: 20),
                WinWaveLoginForm(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
