defmodule Exile.Process.ExecTest do
  use ExUnit.Case, async: true

  alias Exile.Process.Exec
  alias Exile.Process.Nif

  setup_all do
    directory = Path.join(System.tmp_dir!(), "exile-exec-#{System.pid()}")
    File.mkdir!(directory)
    on_exit(fn -> File.rm_rf!(directory) end)

    helper = Path.join(directory, "spawner")
    source = Path.expand("../../scripts/startup_helper.c", __DIR__)
    {output, status} = System.cmd("cc", ["-std=c99", "-Wall", "-Werror", source, "-o", helper])
    assert status == 0, output
    {:ok, helper: helper, directory: directory}
  end

  test "reports a helper exit instead of a socket timeout", %{helper: helper} do
    error = assert_raise Exile.Process.Error, fn -> start_helper(helper, "exit") end
    assert error.reason == :spawner_exit
    assert error.exit_status == 23
    refute error.message =~ "timeout"
  end

  test "reports a helper that cannot be executed", %{directory: directory} do
    helper = Path.join(directory, "missing_interpreter")
    File.write!(helper, "#!/nonexistent/interpreter\n")
    File.chmod!(helper, 0o755)

    error = assert_raise Exile.Process.Error, fn -> start_helper(helper, "exit") end
    assert error.reason == :spawner_exit
    assert error.exit_status != 0
  end

  test "times out and closes the port if the helper is never ready", %{helper: helper} do
    error =
      assert_raise Exile.Process.Error, fn -> start_helper(helper, "no_ready", timeout: 200) end

    assert error.operation == :await_ready
    assert error.reason == :timeout

    {:links, links} = Process.info(self(), :links)
    refute Enum.any?(links, &is_port/1)
  end

  test "fails at once if the helper is ready but never connected", %{helper: helper} do
    error = assert_raise Exile.Process.Error, fn -> start_helper(helper, "no_connect") end
    assert error.operation == :accept
    assert error.reason == :not_ready
  end

  test "fails at once if the helper is ready but sent nothing", %{helper: helper} do
    error = assert_raise Exile.Process.Error, fn -> start_helper(helper, "no_message") end
    assert error.operation == :recvmsg
    assert error.reason == :not_ready
  end

  test "rejects a handshake without file descriptors", %{helper: helper} do
    error = assert_raise Exile.Process.Error, fn -> start_helper(helper, "no_fds") end
    assert error.reason == :invalid_fd_message
  end

  test "the socket is not accessible to other users", %{helper: helper} do
    error =
      assert_raise Exile.Process.Error, fn -> start_helper(helper, "socket_permissions") end

    assert error.exit_status == 0
  end

  test "the command does not inherit the port" do
    {:ok, args} = Exec.normalize_exec_args(["sh", "-c", "echo hi >&4"], stderr: :disable)
    %{port: port} = Exec.start(args, args.stderr)

    assert_receive {^port, {:exit_status, status}}, 1000
    assert status != 0
    refute_received {^port, {:data, _}}
  end

  test "fast commands preserve their handles and exit status" do
    for status <- [0, 7] do
      {:ok, args} = Exec.normalize_exec_args(["sh", "-c", "exit #{status}"], stderr: :consume)
      %{port: port, stdin: stdin, stdout: stdout, stderr: stderr} = Exec.start(args, args.stderr)
      monitor = Port.monitor(port)

      assert_receive {^port, {:exit_status, ^status}}, 1000
      assert_receive {:DOWN, ^monitor, :port, ^port, _reason}
      assert Exec.os_pid(port) == :undefined
      assert :ok = Nif.nif_close(stdin)
      assert :ok = Nif.nif_close(stdout)
      assert :ok = Nif.nif_close(stderr)
    end
  end

  defp start_helper(helper, mode, opts \\ []) do
    {:ok, args} = Exec.normalize_exec_args(["true", mode], stderr: :consume)
    Exec.start(args, :consume, [spawner: helper] ++ opts)
  end
end
