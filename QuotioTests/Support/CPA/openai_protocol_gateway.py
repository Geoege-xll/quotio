"""仅用假密钥与 loopback 验证实际 CPA 二进制；禁止真实凭据目录及外网访问。"""
import hashlib
import http.server
import json
import pathlib
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request

records = []
forced_errors = []
patch = json.loads(pathlib.Path(sys.argv[2]).read_text())
groups = patch["api-keys"]
family = "codex" if groups.get("codex") else "openai-compatibility"
expected_path = "/v1/responses" if family == "codex" else "/deployment/v1/chat/completions"


class Gateway(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        # 仅输出协议字段与假工具名称，不记录真实认证头或客户端提示词。
        records.append({"path": self.path, "model": body.get("model"),
                        "has_legacy_limit": "max_tokens" in body,
                        "max_output_tokens": body.get("max_output_tokens"),
                        "max_tokens": body.get("max_tokens"),
                        "max_completion_tokens": body.get("max_completion_tokens"),
                        "reasoning": body.get("reasoning"), "tools": body.get("tools", []),
                        "reasoning_effort": body.get("reasoning_effort"),
                        "tool_choice": body.get("tool_choice"), "parallel_tool_calls": body.get("parallel_tool_calls"),
                        "uses_fixture_key": self.headers.get("Authorization") == "Bearer fixture-upstream"})
        if forced_errors:
            status = forced_errors.pop(0)
            data = json.dumps({"error": {"type": "fixture_error", "message": "Synthetic upstream failure"}}).encode()
            self.send_response(status)
        elif self.path != expected_path or (family == "codex" and "max_tokens" in body):
            data = json.dumps({"error": {"type": "invalid_request_error", "message": "Wrong OpenAI protocol or max_tokens"}}).encode()
            self.send_response(400)
        elif family == "codex":
            response = {"id": "resp_fixture", "object": "response", "status": "completed", "model": body["model"],
                        "output": [{"id": "msg_fixture", "type": "message", "role": "assistant", "status": "completed",
                                    "content": [{"type": "output_text", "text": "fixture-ok", "annotations": []}]}],
                        "usage": {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}}
            events = [{"type": "response.created", "response": dict(response, status="in_progress", output=[])},
                      {"type": "response.output_text.delta", "item_id": "msg_fixture", "output_index": 0,
                       "content_index": 0, "delta": "fixture-ok"},
                      {"type": "response.completed", "response": response}]
            data = "".join("event: " + event["type"] + "\ndata: " + json.dumps(event) + "\n\n" for event in events).encode()
            self.send_response(200)
        else:
            if body.get("stream"):
                chunk = {"id": "chat_fixture", "object": "chat.completion.chunk", "model": body["model"],
                         "choices": [{"index": 0, "delta": {"role": "assistant", "content": "fixture-ok"}, "finish_reason": None}]}
                end = dict(chunk, choices=[{"index": 0, "delta": {}, "finish_reason": "stop"}],
                           usage={"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2})
                data = ("data: " + json.dumps(chunk) + "\n\ndata: " + json.dumps(end) + "\n\ndata: [DONE]\n\n").encode()
            else:
                data = json.dumps({"id": "chat_fixture", "object": "chat.completion", "model": body["model"],
                                   "choices": [{"index": 0, "message": {"role": "assistant", "content": "fixture-ok"}, "finish_reason": "stop"}],
                                   "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2}}).encode()
            self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if family == "codex" or body.get("stream") else "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


binary = sys.argv[1]
assert not groups.get("openai-compatibility" if family == "codex" else "codex"), "夹具不允许混入其它通道"
assert all(key["api-key"] == "fixture-upstream" for group in groups[family] for key in group["keys"])
gateway = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Gateway)
threading.Thread(target=gateway.serve_forever, daemon=True).start()
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
results = []
observations = {}
# 仅在非 Codex 形状的用例验证一个模式已知的、单密钥受管理组的完整删除。
probe_convergence = family == "openai-compatibility"
manual_models = {"fixture-glm-bare", "fixture/manual-glm"}

try:
    with tempfile.TemporaryDirectory(prefix="quotio-openai-runtime-", dir=sys.argv[3]) as raw:
        root = pathlib.Path(raw)
        with socket.socket() as port_socket:
            port_socket.bind(("127.0.0.1", 0))
            port = port_socket.getsockname()[1]
        for group in groups[family]:
            # 只替换测试传输地址，凭据族、模型别名、请求头、权重均来自被测生产补丁。
            assert group["base-url"] in ["https://api.openai.com/v1", "https://third-party.invalid/deployment/v1"]
            prefix = "/v1" if family == "codex" else "/deployment/v1"
            group["base-url"] = "http://127.0.0.1:%d%s" % (gateway.server_port, prefix)
        (root / "auth").mkdir()
        (root / "home").mkdir()
        if probe_convergence:
            assert len(groups[family]) == 1 and len(groups[family][0]["keys"]) == 1
            protected_label = groups[family][0]["name"]
            assert " (Quotio " in protected_label
            groups["claude"] = [{"name": "Fixture manual GLM", "keys": [{"api-key": "fixture-manual-glm"}],
                                 "base-url": "http://127.0.0.1:%d" % gateway.server_port,
                                 "models": [{"name": name, "alias": name} for name in sorted(manual_models)]}]
        config = {"config-version": 8, "server": {"host": "127.0.0.1", "port": port},
                  "management": {"secret-key": "fixture-management", "disable-control-panel": True},
                  "access": {"api-keys": ["fixture-client"]}, "oauth": {"auth-dir": str(root / "auth")}, "api-keys": groups}
        # 迁移后的别名推理规则来自同一份生产 PATCH，不能在夹具里人工修正 effort 掩盖遗漏。
        config["requests"] = patch.get("requests", {})
        if not probe_convergence:
            config["routing"] = {"retry": {"request-retry": 1}, "cooldown": {"disable-cooling": True}}
        config["observability"] = {"usage": {"usage-statistics-enabled": True}}
        config_file = root / "config.json"
        config_file.write_text(json.dumps(config))
        # CPA 使用本地模型目录，出站只有本地假网关可用；额外拒绝真实账号和钥匙串文件读取。
        profile = '(version 1) (allow default) (deny network-outbound) (allow network-outbound (remote ip "localhost:*"))'
        for protected in [".cli-proxy-api", ".claude", "Library/Keychains"]:
            profile += ' (deny file-read* (subpath %s))' % json.dumps(str(pathlib.Path.home() / protected))
        with (root / "runtime.log").open("w") as log:
            # 环境白名单阻止继承真实 HOME、CPA 配置、系统凭据变量或代理设置。
            environment = {"PATH": "/usr/bin:/bin", "HOME": str(root / "home"), "TMPDIR": str(root)}
            def start_proxy():
                return subprocess.Popen(["/usr/bin/sandbox-exec", "-p", profile, binary,
                                         "-config", str(config_file), "--local-model"], cwd=root, env=environment,
                                        stdout=log, stderr=log)

            def stop_proxy(instance):
                instance.terminate()
                try:
                    instance.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    instance.kill()
                    instance.wait()

            process = start_proxy()
            try:
                def request_json(path, *, patch_body=None, if_match=None, management=True, anonymous=False):
                    headers = {} if anonymous else {"Authorization": "Bearer fixture-management" if management else "Bearer fixture-client"}
                    if if_match is not None:
                        headers["If-Match"] = if_match
                    body = None if patch_body is None else json.dumps(patch_body).encode()
                    if body is not None:
                        headers["Content-Type"] = "application/json"
                    prefix = "/v8/management" if management else ""
                    request = urllib.request.Request(f"http://127.0.0.1:{port}{prefix}{path}", body, headers,
                                                     method="GET" if body is None else "PATCH")
                    try:
                        response = opener.open(request, timeout=2)
                    except urllib.error.HTTPError as error:
                        response = error
                    with response:
                        return response.status, response.headers.get("ETag"), json.load(response)

                def credentials():
                    status, _, body = request_json("/credentials")
                    assert status == 200 and isinstance(body.get("files"), list), "synthetic credential directory unavailable"
                    return body["files"]

                def catalog():
                    status, _, body = request_json("/v1/models", management=False)
                    assert status == 200, "synthetic public model directory unavailable"
                    return {entry["id"] for entry in body["data"]}

                def wait_for_config(expected_bytes=None):
                    for _ in range(100):
                        assert process.poll() is None, "isolated CPA exited during startup"
                        try:
                            status, tag, body = request_json("/config")
                            # 首次启动可能重写配置，比较当时的实际字节；重启时额外要求仍是已接受的快照。
                            disk_bytes = config_file.read_bytes()
                            disk_tag = '"' + hashlib.sha256(disk_bytes).hexdigest() + '"'
                            if status == 200 and tag == disk_tag and (expected_bytes is None or disk_bytes == expected_bytes):
                                return body
                        except (OSError, ValueError):
                            pass
                        time.sleep(.1)
                    raise AssertionError("isolated CPA did not present the fixture config version")

                wait_for_config()
                schema = {"type": "object", "properties": {"value": {"type": "string"}}}
                tool = {"name": "fixture_tool", "description": "fixture", "parameters": schema}
                cases = [("messages", {"max_tokens": 65536,
                                      "messages": [{"role": "user", "content": "fixture only"}],
                                      "tools": [{"name": "fixture_tool", "description": "fixture", "input_schema": schema}],
                                      "tool_choice": {"type": "tool", "name": "fixture_tool", "disable_parallel_tool_use": True}}),
                         ("chat/completions", {"max_completion_tokens": 1234, "reasoning_effort": "xhigh",
                                               "messages": [{"role": "user", "content": "fixture only"}],
                                               "tools": [{"type": "function", "function": tool}],
                                               "tool_choice": {"type": "function", "function": {"name": "fixture_tool"}},
                                               "parallel_tool_calls": False})]
                if family == "codex":
                    cases.append(("responses", {"max_output_tokens": 4321, "input": "fixture only",
                                                "reasoning": {"effort": "xhigh"}, "tools": [dict(tool, type="function")],
                                                "tool_choice": {"type": "function", "name": "fixture_tool"}, "parallel_tool_calls": False}))
                for endpoint, source in cases:
                    for streaming in [False, True]:
                        # Messages 故意不传 effort，仅依赖生产迁移生成的旧 alias 规则。
                        payload = dict(source, model="fixture-route", stream=streaming)
                        request = urllib.request.Request("http://127.0.0.1:%d/v1/%s" % (port, endpoint),
                                                         json.dumps(payload).encode(), {"Content-Type": "application/json",
                                                         "x-api-key": "fixture-client", "anthropic-version": "2023-06-01"})
                        with opener.open(request, timeout=10) as response:
                            data = response.read().decode()
                            results.append({"status": response.status, "source": endpoint, "stream": streaming, "content_ok": "fixture-ok" in data})
                # 原始队列仅存于这个假 CPA 实例；输出字段是否存在及是否关联，不输出原始值。
                queue = []
                for _ in range(20):
                    status, _, events = request_json("/observability/usage/queue?count=100")
                    assert status == 200 and isinstance(events, list), "synthetic usage queue unavailable"
                    queue.extend(events)
                    if len(queue) >= len(results):
                        break
                    time.sleep(.1)
                directory = credentials()
                protocol_request_count = len(records)
                directory_ids = {entry.get("id") for entry in directory if entry.get("id")}
                directory_indices = {entry.get("auth_index") for entry in directory if entry.get("auth_index")}
                observations["usage"] = {"count": len(queue),
                    "successful": sum(event.get("failed") is False for event in queue),
                    "auth_id_in_current_directory": sum(event.get("auth_id") in directory_ids for event in queue),
                    "auth_index_in_current_directory": sum(event.get("auth_index") in directory_indices for event in queue),
                    "has_auth_id": sum(bool(event.get("auth_id")) for event in queue),
                    "has_auth_index": sum(bool(event.get("auth_index")) for event in queue),
                    "has_auth_type": sum(bool(event.get("auth_type")) for event in queue),
                    "alias_matches_fixture": sum(event.get("alias") == "fixture-route" for event in queue),
                    "response_model_matches_upstream": sum(event.get("response_model") == "gpt-6.1-sol" for event in queue)}
                if probe_convergence:
                    # 校验执行事件里的真实分组身份，输出计数即可，不输出 CPA 内部名称或 UUID。
                    owner_suffix = " (quotio " + protected_label.rsplit(" (Quotio ", 1)[1].lower()
                    observations["usage"]["matches_managed_group"] = sum(
                        str(event.get("provider", "")).lower().startswith("openai-compatible-")
                        and str(event.get("provider", "")).lower().endswith(owner_suffix) for event in queue)
                    def registered(entries):
                        return sum(file.get("runtime_only") is True and file.get("disabled") is False
                                   and file.get("label") == protected_label for file in entries)

                    initial_registration = registered(directory)
                    initial_catalog = catalog()
                    before_bytes = config_file.read_bytes()
                    status, original_tag, _ = request_json("/config")
                    exact_tag = status == 200 and original_tag == '"' + hashlib.sha256(before_bytes).hexdigest() + '"'
                    external_status, fresh_tag, _ = request_json("/config", patch_body={"routing": {"strategy": "fill-first"}},
                                                                 if_match=original_tag)
                    external_bytes = config_file.read_bytes()
                    patch = {"api-keys": {family: []}}
                    stale_status, _, _ = request_json("/config", patch_body=patch, if_match=original_tag)
                    stale_preserved = config_file.read_bytes() == external_bytes
                    fresh_status, final_tag, _ = request_json("/config", patch_body=patch, if_match=fresh_tag)
                    final_bytes = config_file.read_bytes()
                    observed = False
                    deadline = time.monotonic() + 3
                    while time.monotonic() < deadline:
                        if "fixture-route" not in catalog():
                            observed = "fixture-route" in initial_catalog
                            break
                        time.sleep(.1)
                    _, _, config_after = request_json("/config")
                    after_catalog = catalog()
                    # 重启同一个隔离配置，验证目录不是短暂的热更新结果，未知归属的模型仍存在。
                    stop_proxy(process)
                    process = start_proxy()
                    restarted_config = wait_for_config(final_bytes)
                    restarted_catalog = catalog()
                    observations["conditional"] = {"exact_tag": exact_tag, "external_status": external_status,
                        "stale_status": stale_status, "stale_preserved_external_bytes": stale_preserved,
                        "fresh_status": fresh_status,
                        "accepted_tag_matches_saved_bytes": final_tag == '"' + hashlib.sha256(final_bytes).hexdigest() + '"',
                        "credential_directory_has_match": initial_registration == 1,
                        "runtime_catalog_removal_observed": observed,
                        "manual_models_before_and_after": manual_models <= initial_catalog and manual_models <= after_catalog,
                        "external_strategy_preserved": config_after.get("routing", {}).get("strategy") == "fill-first",
                        "restart_preserved_catalog_and_strategy": "fixture-route" not in restarted_catalog
                            and manual_models <= restarted_catalog and config_file.read_bytes() == final_bytes
                            and restarted_config.get("routing", {}).get("strategy") == "fill-first"}
                    # 写入已被真实 CPA 持久化，但调用方故意不收响应。不同会话重新读盘后再恢复归属。
                    recovery_patch = {"api-keys": {family: groups[family]}}
                    body = json.dumps(recovery_patch).encode()
                    with socket.create_connection(("127.0.0.1", port), timeout=2) as lost:
                        fields = ["PATCH /v8/management/config HTTP/1.1", f"Host: 127.0.0.1:{port}",
                                  "Authorization: Bearer fixture-management", f"If-Match: {final_tag}",
                                  "Content-Type: application/json", f"Content-Length: {len(body)}", "Connection: close"]
                        lost.sendall(("\r\n".join(fields) + "\r\n\r\n").encode() + body)
                        # 等待磁盘变化，但从不读取响应；关闭连接后验证另一个进程仍能看到变化。
                        for _ in range(30):
                            if config_file.read_bytes() != final_bytes:
                                break
                            time.sleep(.1)
                        committed = config_file.read_bytes()
                        assert committed != final_bytes, "the isolated lost-response write was not persisted"
                    stop_proxy(process)
                    process = start_proxy()
                    recovery_config = wait_for_config(committed)
                    assert set(entry["name"] for entry in recovery_config["api-keys"][family]) == {protected_label}
                    assert "fixture-route" in catalog()
                    # 只在临时夹具目录把合成配置交给 Swift 对账函数验证，不在日志或 stdout 输出配置和凭据。
                    pathlib.Path(sys.argv[2] + ".recovery").write_text(json.dumps({
                        "before": final_bytes.decode(), "patch": body.decode(), "after": committed.decode()}))
                    unauthenticated_before, _, _ = request_json("/v1/models", management=False, anonymous=True)
                    commit_tag = '"' + hashlib.sha256(committed).hexdigest() + '"'
                    clear_status, _, _ = request_json("/config", patch_body={"access": {"api-keys": []}}, if_match=commit_tag)
                    assert clear_status == 200, "isolated keyless configuration was not accepted"
                    keys_status, _, keys = request_json("/config/access/api-keys")
                    explicit_empty = keys_status == 200 and keys == []
                    keyless_observed = False
                    # 和应用同样，只在本进程目标节点明确返回空数组后才尝试无认证目录读取。
                    if explicit_empty:
                        for _ in range(30):
                            status, _, body = request_json("/v1/models", management=False, anonymous=True)
                            if status == 200 and {entry["id"] for entry in body["data"]} >= (manual_models | {"fixture-route"}):
                                keyless_observed = True
                                break
                            time.sleep(.1)
                    observations["keyless"] = {"keyed_status_without_header": unauthenticated_before,
                        "explicit_empty": explicit_empty, "keys_status": keys_status,
                        "keyless_catalog_observed": keyless_observed}
                else:
                    # 两个请求分别记录瞬态故障与无法重试的故障；只报告次数和字段是否存在。
                    # 在条件删除的实验中不要触发 cooldown，以免目录变化来自请求故障而非配置写入。
                    def shaped_request():
                        request = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions",
                            json.dumps({"model": "fixture-route", "messages": [{"role": "user", "content": "synthetic"}]}).encode(),
                            {"Content-Type": "application/json", "Authorization": "Bearer fixture-client"})
                        try:
                            response = opener.open(request, timeout=8)
                        except urllib.error.HTTPError as error:
                            response = error
                        with response:
                            response.read()
                            return response.status

                    forced_errors.append(503)
                    status_after_transient = shaped_request()
                    transient_attempts = len(records) - protocol_request_count
                    failure_start = len(records)
                    forced_errors.clear()
                    forced_errors.append(400)
                    failure_status = shaped_request()
                    error_events = []
                    for _ in range(20):
                        status, _, events = request_json("/observability/usage/queue?count=100")
                        assert status == 200 and isinstance(events, list)
                        error_events.extend(events)
                        if len(error_events) >= 2:
                            break
                        time.sleep(.1)
                    observations["error_paths"] = {"transient_status": status_after_transient,
                        "transient_upstream_attempts": transient_attempts, "failure_status": failure_status,
                        "failure_upstream_attempts": len(records) - failure_start, "events": len(error_events),
                        "failed_events": sum(event.get("failed") is True for event in error_events),
                        "matching_auth_id": sum(event.get("auth_id") in directory_ids for event in error_events),
                        "matching_auth_index": sum(event.get("auth_index") in directory_indices for event in error_events)}
            finally:
                stop_proxy(process)
finally:
    gateway.shutdown()
print(json.dumps({"results": results, "requests": records[:protocol_request_count], "observations": observations}))
