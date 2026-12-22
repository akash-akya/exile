defmodule Exile.Process.Exec do
  @moduledoc false

  alias Exile.Process.Error
  alias Exile.Process.Nif
  alias Exile.Process.Pipe
  alias Exile.Process.State

  @type args :: %{
          cmd_with_args: [String.t()],
          cd: String.t(),
          env: [{String.t(), String.t()}]
        }

  @type handles :: %{
          port: port(),
          stdin: Pipe.fd(),
          stdout: Pipe.fd(),
          stderr: Pipe.fd() | nil
        }

  @startup_timeout 10_000

  # Must match READY in c_src/spawner.c.
  @ready "R"

  # The helper sends the pipes over the socket, then writes @ready to the port.
  # Wait on the port, never on the socket: a waiting accept can fail spuriously
  # (erlang/otp#12421).
  @spec start(args, State.stderr_mode(), keyword()) :: handles()
  def start(args, stderr_mode, opts \\ []) do
    spawner = Keyword.get(opts, :spawner, spawner_path())
    timeout = Keyword.get(opts, :timeout, @startup_timeout)
    socket_path = socket_path()

    listener =
      case :socket.open(:local, :stream, :default) do
        {:ok, listener} -> listener
        {:error, reason} -> raise startup_error(:open, reason, spawner)
      end

    try do
      with :ok <- listen(listener, socket_path),
           {:ok, port} <- open_port(spawner, [socket_path, to_string(stderr_mode)], args),
           {:ok, handles} <- receive_handles(port, listener, socket_path, stderr_mode, timeout) do
        handles
      else
        {:error, {operation, reason}} -> raise startup_error(operation, reason, spawner)
      end
    after
      :socket.close(listener)
      File.rm(socket_path)
    end
  end

  defp listen(listener, socket_path) do
    with :ok <- socket_bind(listener, socket_path),
         # Only our user may connect. Nobody can before listen.
         :ok <- File.chmod(socket_path, 0o600),
         :ok <- :socket.listen(listener) do
      :ok
    else
      {:error, reason} -> {:error, {:listen, reason}}
    end
  end

  defp open_port(spawner, spawner_args, %{cmd_with_args: cmd_with_args, cd: cd, env: env}) do
    opts =
      [:exit_status, :binary, args: spawner_args ++ cmd_with_args] ++
        prune_nils(env: env, cd: cd)

    {:ok, Port.open({:spawn_executable, spawner}, opts)}
  rescue
    error in ErlangError -> {:error, {:port_open, error.original}}
    ArgumentError -> {:error, {:port_open, :badarg}}
    SystemLimitError -> {:error, {:port_open, :system_limit}}
  end

  defp receive_handles(port, listener, socket_path, stderr_mode, timeout) do
    # Before waiting, so that a stuck helper dies with its owner.
    watch(port, socket_path)

    with :ok <- await_ready(port, timeout),
         {:ok, msg} <- receive_message(listener),
         {:ok, {stdin, stdout, stderr}} <- take_fds(msg, stderr_mode) do
      {:ok, %{port: port, stdin: stdin, stdout: stdout, stderr: stderr}}
    else
      {:error, _} = error ->
        stop_port(port)
        error
    end
  end

  defp await_ready(port, timeout) do
    receive do
      {^port, {:data, @ready}} -> :ok
      {^port, {:exit_status, status}} -> {:error, {:await_ready, {:spawner_exit, status}}}
    after
      timeout -> {:error, {:await_ready, :timeout}}
    end
  end

  # The helper is ready, so the connection and its message are already queued.
  # `:select` means they are not.
  defp receive_message(listener) do
    case :socket.accept(listener, :nowait) do
      {:ok, socket} ->
        result = :socket.recvmsg(socket, :nowait)
        :socket.close(socket)

        case result do
          {:ok, msg} -> {:ok, msg}
          {:select, _} -> {:error, {:recvmsg, :not_ready}}
          {:error, reason} -> {:error, {:recvmsg, reason}}
        end

      {:select, _} ->
        {:error, {:accept, :not_ready}}

      {:error, reason} ->
        {:error, {:accept, reason}}
    end
  end

  defp take_fds(msg, stderr_mode) do
    # Own every fd before checking anything, so that a bad message leaks none.
    fds =
      for %{level: :socket, type: :rights, data: data} <- msg.ctrl,
          <<fd::native-32 <- data>> do
        Nif.nif_create_fd(fd)
      end

    truncated? = :ctrunc in msg.flags

    case fds do
      [{:ok, stdin}, {:ok, stdout}, {:ok, stderr}] when not truncated? ->
        if stderr_mode == :consume do
          {:ok, {stdin, stdout, stderr}}
        else
          Nif.nif_close(stderr)
          {:ok, {stdin, stdout, nil}}
        end

      _ ->
        for {:ok, fd} <- fds, do: Nif.nif_close(fd)

        cond do
          :error in fds -> {:error, {:create_fd, :error}}
          truncated? -> {:error, {:recvmsg, :truncated_fd_message}}
          true -> {:error, {:recvmsg, :invalid_fd_message}}
        end
    end
  end

  defp startup_error(operation, reason, spawner) do
    {reason, exit_status, detail} =
      case reason do
        {:spawner_exit, status} -> {:spawner_exit, status, "spawner exited with status #{status}"}
        reason -> {reason, nil, inspect(reason)}
      end

    %Error{
      message: "startup failed during #{operation}: #{detail} (helper: #{spawner})",
      operation: operation,
      reason: reason,
      helper_path: spawner,
      exit_status: exit_status
    }
  end

  defp stop_port(port) do
    # Closing the port does not kill the helper.
    with {:ok, os_pid} <- os_pid(port), do: Nif.nif_kill(os_pid, :sigkill)

    try do
      Port.close(port)
    rescue
      # already closed
      ArgumentError -> :ok
    end
  end

  defp watch(port, socket_path) do
    with {:ok, os_pid} <- os_pid(port) do
      Exile.Watcher.watch(self(), os_pid, socket_path)
    end

    :ok
  end

  @spec normalize_exec_args(nonempty_list(), keyword()) ::
          {:ok,
           %{
             cmd_with_args: nonempty_list(),
             cd: charlist,
             env: env,
             stderr: :console | :redirect_to_stdout | :disable | :consume
           }}
          | {:error, String.t()}
  def normalize_exec_args(cmd_with_args, opts) do
    with {:ok, cmd} <- normalize_cmd(cmd_with_args),
         {:ok, args} <- normalize_cmd_args(cmd_with_args),
         :ok <- validate_opts_fields(opts),
         {:ok, cd} <- normalize_cd(opts[:cd]),
         {:ok, stderr} <- normalize_stderr(opts[:stderr]),
         {:ok, env} <- normalize_env(opts[:env]) do
      {:ok, %{cmd_with_args: [cmd | args], cd: cd, env: env, stderr: stderr}}
    end
  end

  @spec spawner_path :: String.t()
  defp spawner_path do
    :filename.join(:code.priv_dir(:exile), "spawner")
  end

  # skip type warning till we change min OTP version to 24.
  @dialyzer {:nowarn_function, socket_bind: 2}
  defp socket_bind(sock, path) do
    case :socket.bind(sock, %{family: :local, path: path}) do
      :ok -> :ok
      # for compatibility with OTP version < 24
      {:ok, _} -> :ok
      other -> other
    end
  end

  @spec socket_path() :: String.t()
  defp socket_path do
    str = :crypto.strong_rand_bytes(16) |> Base.url_encode64() |> binary_part(0, 16)
    Path.join(System.tmp_dir!(), str)
  end

  @spec prune_nils(keyword()) :: keyword()
  defp prune_nils(kv) do
    Enum.reject(kv, fn {_, v} -> is_nil(v) end)
  end

  @doc false
  @spec os_pid(port()) :: {:ok, pos_integer()} | :undefined
  def os_pid(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} when is_integer(os_pid) and os_pid > 0 ->
        {:ok, os_pid}

      nil ->
        :undefined
    end
  end

  @spec normalize_cmd(nonempty_list()) :: {:ok, nonempty_list()} | {:error, binary()}
  defp normalize_cmd(arg) do
    case arg do
      [cmd | _] when is_binary(cmd) ->
        path = System.find_executable(cmd)

        if path do
          {:ok, to_charlist(path)}
        else
          {:error, "command not found: #{inspect(cmd)}"}
        end

      _ ->
        {:error, "`cmd_with_args` must be a list of strings, Please check the documentation"}
    end
  end

  defp normalize_cmd_args([_ | args]) do
    if Enum.all?(args, &is_binary/1) do
      {:ok, Enum.map(args, &to_charlist/1)}
    else
      {:error, "command arguments must be list of strings. #{inspect(args)}"}
    end
  end

  @spec normalize_cd(binary) :: {:ok, charlist()} | {:error, String.t()}
  defp normalize_cd(cd) do
    case cd do
      nil ->
        {:ok, ~c""}

      cd when is_binary(cd) ->
        if File.exists?(cd) && File.dir?(cd) do
          {:ok, to_charlist(cd)}
        else
          {:error, "`:cd` must be valid directory path"}
        end

      _ ->
        {:error, "`:cd` must be a binary string"}
    end
  end

  @type env :: list({String.t(), String.t()})

  @spec normalize_env(env) :: {:ok, env} | {:error, String.t()}
  defp normalize_env(env) do
    case env do
      nil ->
        {:ok, []}

      env when is_list(env) or is_map(env) ->
        env =
          Enum.map(env, fn {key, value} ->
            {to_charlist(key), to_charlist(value)}
          end)

        {:ok, env}

      _ ->
        {:error, "`:env` must be a map or list of `{string, string}`"}
    end
  end

  @spec normalize_stderr(stderr :: :console | :redirect_to_stdout | :disable | :consume | nil) ::
          {:ok, :console | :redirect_to_stdout | :disable | :consume} | {:error, String.t()}
  defp normalize_stderr(stderr) do
    case stderr do
      nil ->
        {:ok, :console}

      stderr when stderr in [:redirect_to_stdout, :console, :disable, :consume] ->
        {:ok, stderr}

      _ ->
        {:error,
         ":stderr must be an atom and one of :redirect_to_stdout, :console, :disable, :consume"}
    end
  end

  @spec validate_opts_fields(keyword) :: :ok | {:error, String.t()}
  defp validate_opts_fields(opts) do
    {_, additional_opts} = Keyword.split(opts, [:cd, :env, :stderr])

    if Enum.empty?(additional_opts) do
      :ok
    else
      {:error, "invalid opts: #{inspect(additional_opts)}"}
    end
  end
end
