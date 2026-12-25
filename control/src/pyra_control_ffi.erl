-module(pyra_control_ffi).

-export([
    main/0,
    start_spine_monitor/1,
    start_workload_coord/2,
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).

-define(SUP_NAME, pyra_root_supervisor).
-define(SPINE_NAME, pyra_spine_monitor).
-define(COORD_NAME, pyra_workload_coordinator).

-define(OP_PING, 1).
-define(OP_PONG, 2).
-define(OP_FENCE_EPOCH, 3).
-define(OP_ACK, 5).
-define(OP_QUERY_COMMITTED, 8).

%% -------------------------------------------------------------------------
%% Entry point
%% -------------------------------------------------------------------------

main() ->
    Args = init:get_plain_arguments(),
    case parse_args(Args, default_opts()) of
        {ok, Opts0} ->
            case resolve_opts(Opts0) of
                {ok, Opts} ->
                    run_supervisor(Opts);
                {error, Msg} ->
                    io:format(standard_error, "pyra-control: ~s~n", [Msg]),
                    halt(2)
            end;
        {error, Msg} ->
            io:format(standard_error, "pyra-control: ~s~n", [Msg]),
            halt(2)
    end.

default_opts() ->
    #{
        socket => undefined,
        total_batches => undefined,
        spine_bin => undefined,
        python_bin => undefined,
        spine_pid_file => undefined,
        pause_on_cursor => undefined,
        ready_file => undefined,
        pause_ms => undefined,
        max_restarts => 16
    }.

parse_args([], Opts) ->
    {ok, Opts};
parse_args(["--socket", Val | Rest], Opts) ->
    parse_args(Rest, Opts#{socket => Val});
parse_args(["--total-batches", Val | Rest], Opts) ->
    parse_int_opt(Val, total_batches, Rest, Opts);
parse_args(["--spine-bin", Val | Rest], Opts) ->
    parse_args(Rest, Opts#{spine_bin => Val});
parse_args(["--python-bin", Val | Rest], Opts) ->
    parse_args(Rest, Opts#{python_bin => Val});
parse_args(["--spine-pid-file", Val | Rest], Opts) ->
    parse_args(Rest, Opts#{spine_pid_file => Val});
parse_args(["--pause-on-cursor", Val | Rest], Opts) ->
    parse_int_opt(Val, pause_on_cursor, Rest, Opts);
parse_args(["--ready-file", Val | Rest], Opts) ->
    parse_args(Rest, Opts#{ready_file => Val});
parse_args(["--pause-ms", Val | Rest], Opts) ->
    parse_int_opt(Val, pause_ms, Rest, Opts);
parse_args(["--max-restarts", Val | Rest], Opts) ->
    parse_int_opt(Val, max_restarts, Rest, Opts);
parse_args([Other | _], _Opts) ->
    {error, io_lib:format("unknown or incomplete argument: ~s", [Other])}.

parse_int_opt(Val, Key, Rest, Opts) ->
    try
        N = list_to_integer(Val),
        parse_args(Rest, Opts#{Key => N})
    catch
        error:badarg ->
            {error, io_lib:format("invalid integer for ~p: ~s", [Key, Val])}
    end.

resolve_opts(Opts) ->
    case {maps:get(socket, Opts), maps:get(total_batches, Opts)} of
        {undefined, _} ->
            {error, "missing required --socket"};
        {_, undefined} ->
            {error, "missing required --total-batches"};
        {Sock, _Total} when length(Sock) > 103 ->
            {error, io_lib:format("socket path exceeds 103 bytes: ~p", [length(Sock)])};
        {_Sock, Total} when Total < 0 ->
            {error, "--total-batches must be >= 0"};
        {Sock, Total} ->
            SpineBin = resolve_bin(maps:get(spine_bin, Opts), "PYRA_SPINE_BIN", "pyra-spine"),
            PyBin = resolve_bin(maps:get(python_bin, Opts), "PYRA_PYTHON_BIN", "python3"),
            case {SpineBin, PyBin} of
                {undefined, _} ->
                    {error, "could not resolve pyra-spine (--spine-bin or PYRA_SPINE_BIN)"};
                {_, undefined} ->
                    {error, "could not resolve python (--python-bin or PYRA_PYTHON_BIN)"};
                {SB, PB} ->
                    {ok, Opts#{
                        socket => Sock,
                        total_batches => Total,
                        spine_bin => SB,
                        python_bin => PB
                    }}
            end
    end.

resolve_bin(Val, _EnvVar, _Fallback) when is_list(Val), Val =/= "" ->
    Val;
resolve_bin(_Val, EnvVar, Fallback) ->
    case os:getenv(EnvVar) of
        false ->
            case os:find_executable(Fallback) of
                false -> undefined;
                Path -> Path
            end;
        "" ->
            case os:find_executable(Fallback) of
                false -> undefined;
                Path -> Path
            end;
        Path ->
            Path
    end.

%% -------------------------------------------------------------------------
%% Root OTP supervisor (rest_for_one)
%% -------------------------------------------------------------------------

run_supervisor(Opts) ->
    Self = self(),
    case supervisor:start_link({local, ?SUP_NAME}, ?MODULE, {sup, Opts, Self}) of
        {ok, SupPid} ->
            unlink(SupPid),
            MonRef = erlang:monitor(process, SupPid),
            receive
                {pyra_done, {ok, JsonBin}} ->
                    stop_supervisor(SupPid, MonRef),
                    io:put_chars(standard_io, [JsonBin, $\n]),
                    halt(0);
                {pyra_done, {error, Reason}} ->
                    stop_supervisor(SupPid, MonRef),
                    io:format(standard_error, "pyra-control failed: ~p~n", [Reason]),
                    halt(1);
                {'DOWN', MonRef, process, SupPid, Reason} ->
                    io:format(standard_error, "pyra-control supervisor exited: ~p~n", [Reason]),
                    halt(1)
            after 120000 ->
                stop_supervisor(SupPid, MonRef),
                io:format(standard_error, "pyra-control timed out~n", []),
                halt(1)
            end;
        {error, Reason} ->
            io:format(standard_error, "pyra-control failed to start supervisor: ~p~n", [Reason]),
            halt(1)
    end.

stop_supervisor(SupPid, MonRef) ->
    erlang:demonitor(MonRef, [flush]),
    catch exit(SupPid, shutdown),
    timer:sleep(10),
    ok.

start_spine_monitor(Opts) ->
    gen_server:start_link({local, ?SPINE_NAME}, ?MODULE, {spine, Opts}, []).

start_workload_coord(Opts, Waiter) ->
    gen_server:start_link({local, ?COORD_NAME}, ?MODULE, {coord, Opts, Waiter}, []).

%% -------------------------------------------------------------------------
%% Combined OTP callbacks (tagged init/1 for supervisor & gen_server roles)
%% -------------------------------------------------------------------------

init({sup, Opts, Waiter}) ->
    SupFlags = #{
        strategy => rest_for_one,
        intensity => 10,
        period => 60
    },
    SpineSpec = #{
        id => pyra_spine_monitor,
        start => {?MODULE, start_spine_monitor, [Opts]},
        restart => permanent,
        shutdown => 10000,
        type => worker,
        modules => [?MODULE]
    },
    CoordSpec = #{
        id => pyra_workload_coordinator,
        start => {?MODULE, start_workload_coord, [Opts, Waiter]},
        restart => temporary,
        shutdown => 10000,
        type => worker,
        modules => [?MODULE]
    },
    {ok, {SupFlags, [SpineSpec, CoordSpec]}};

init({spine, Opts}) ->
    process_flag(trap_exit, true),
    SpineBin = maps:get(spine_bin, Opts),
    Sock = maps:get(socket, Opts),
    PidFile = maps:get(spine_pid_file, Opts),
    Port = open_port(
        {spawn_executable, SpineBin},
        [{args, ["--socket", Sock]}, binary, exit_status, use_stdio, {line, 1024}]
    ),
    case await_spine_ready(Port, Sock, 10000) of
        {ok, SpinePid} ->
            ok = write_pid_file(PidFile, SpinePid),
            case doorbell(Sock, frame(?OP_PING, 0, 0, 0, 0, 0, <<0:96>>)) of
                {ok, #{op := ?OP_PONG, epoch := InitEpoch}} ->
                    {ok, #{
                        role => spine,
                        port => Port,
                        socket => Sock,
                        spine_pid => SpinePid,
                        initial_epoch => InitEpoch,
                        stopping => false
                    }};
                {ok, Other} ->
                    stop_spine_port(Port, SpinePid),
                    {stop, {unexpected_pong, Other}};
                {error, Reason} ->
                    stop_spine_port(Port, SpinePid),
                    {stop, {ping_failed, Reason}}
            end;
        {error, Reason} ->
            catch port_close(Port),
            {stop, Reason}
    end;

init({coord, Opts, Waiter}) ->
    Info = gen_server:call(?SPINE_NAME, get_info, 10000),
    State = #{
        role => coord,
        opts => Opts,
        waiter => Waiter,
        spine_pid => maps:get(spine_pid, Info),
        initial_epoch => maps:get(initial_epoch, Info),
        socket => maps:get(socket, Info),
        current_epoch => maps:get(initial_epoch, Info),
        current_cursor => 0,
        total_batches => maps:get(total_batches, Opts),
        attempt => 0,
        restarts => 0,
        worker_port => undefined
    },
    self() ! spawn_worker,
    {ok, State}.

%% SpineMonitor calls
handle_call(get_info, _From, #{role := spine} = State) ->
    Info = #{
        spine_pid => maps:get(spine_pid, State),
        initial_epoch => maps:get(initial_epoch, State),
        socket => maps:get(socket, State)
    },
    {reply, Info, State};
handle_call(fence, _From, #{role := spine, socket := Sock} = State) ->
    Reply = doorbell(Sock, frame(?OP_FENCE_EPOCH, 0, 0, 0, 0, 0, <<0:96>>)),
    {reply, Reply, State};
handle_call(query_committed, _From, #{role := spine, socket := Sock} = State) ->
    Reply = doorbell(Sock, frame(?OP_QUERY_COMMITTED, 0, 0, 0, 0, 0, <<0:96>>)),
    {reply, Reply, State};
handle_call(stop_spine, _From, #{role := spine, port := Port, spine_pid := SpinePid, stopping := false} = State) ->
    ok = stop_spine_port(Port, SpinePid),
    {reply, ok, State#{stopping => true, port => undefined}};
handle_call(stop_spine, _From, #{role := spine, stopping := true} = State) ->
    {reply, ok, State};
handle_call(_Req, _From, State) ->
    {reply, {error, unsupported}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

%% SpineMonitor info
handle_info({Port, {exit_status, _Code}}, #{role := spine, port := Port, stopping := true} = State) ->
    {noreply, State#{port => undefined}};
handle_info({Port, {exit_status, Code}}, #{role := spine, port := Port, stopping := false} = State) ->
    {stop, {spine_exited, Code}, State#{port => undefined}};
handle_info({Port, {data, _}}, #{role := spine, port := Port} = State) ->
    {noreply, State};

%% WorkloadCoordinator info
handle_info(spawn_worker, #{role := coord} = State) ->
    Port = spawn_python_worker(State),
    {noreply, State#{worker_port => Port}};
handle_info({Port, {data, _}}, #{role := coord, worker_port := Port} = State) ->
    {noreply, State};
handle_info({Port, {exit_status, 0}}, #{role := coord, worker_port := Port} = State) ->
    Waiter = maps:get(waiter, State),
    Total = maps:get(total_batches, State),
    case gen_server:call(?SPINE_NAME, query_committed, 10000) of
        {ok, #{op := ?OP_ACK, epoch := FinalEpoch, slot_idx := Committed, digest := Digest}}
                when Committed =:= Total ->
            ok = gen_server:call(?SPINE_NAME, stop_spine, 15000),
            Summary = #{
                spine_pid => maps:get(spine_pid, State),
                initial_epoch => maps:get(initial_epoch, State),
                final_epoch => FinalEpoch,
                restarts => maps:get(restarts, State),
                committed_batches => Committed,
                digest_hex => list_to_binary(bytes_to_hex(Digest))
            },
            JsonBin = iolist_to_binary(json:encode(Summary)),
            Waiter ! {pyra_done, {ok, JsonBin}},
            {stop, normal, State#{worker_port => undefined}};
        Other ->
            _ = catch gen_server:call(?SPINE_NAME, stop_spine, 15000),
            Waiter ! {pyra_done, {error, {commit_mismatch, Total, Other}}},
            {stop, normal, State#{worker_port => undefined}}
    end;
handle_info({Port, {exit_status, Status}}, #{role := coord, worker_port := Port} = State) ->
    Waiter = maps:get(waiter, State),
    Opts = maps:get(opts, State),
    MaxRestarts = maps:get(max_restarts, Opts),
    Restarts = maps:get(restarts, State) + 1,
    Attempt = maps:get(attempt, State) + 1,
    if
        Restarts > MaxRestarts ->
            _ = catch gen_server:call(?SPINE_NAME, stop_spine, 15000),
            Waiter ! {pyra_done, {error, {max_restarts_exceeded, Status, Restarts}}},
            {stop, normal, State#{worker_port => undefined}};
        true ->
            case gen_server:call(?SPINE_NAME, fence, 10000) of
                {ok, #{op := ?OP_ACK, epoch := NewEpoch, cursor := ReplayCursor}} ->
                    NewState = State#{
                        worker_port => undefined,
                        current_epoch => NewEpoch,
                        current_cursor => ReplayCursor,
                        restarts => Restarts,
                        attempt => Attempt
                    },
                    self() ! spawn_worker,
                    {noreply, NewState};
                Other ->
                    _ = catch gen_server:call(?SPINE_NAME, stop_spine, 15000),
                    Waiter ! {pyra_done, {error, {fence_failed, Status, Other}}},
                    {stop, normal, State#{worker_port => undefined}}
            end
    end;
handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, #{role := spine, port := Port, spine_pid := SpinePid, stopping := false})
        when Port =/= undefined ->
    _ = stop_spine_port(Port, SpinePid),
    ok;
terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% -------------------------------------------------------------------------
%% Helpers: OS Ports, ready parsing, 32-byte BE AF_UNIX doorbells
%% -------------------------------------------------------------------------

spawn_python_worker(State) ->
    Opts = maps:get(opts, State),
    PyBin = maps:get(python_bin, Opts),
    Sock = maps:get(socket, State),
    Epoch = maps:get(current_epoch, State),
    Cursor = maps:get(current_cursor, State),
    Total = maps:get(total_batches, State),
    Attempt = maps:get(attempt, State),
    BaseArgs = [
        "-m", "pyra.worker",
        "--socket", Sock,
        "--epoch", integer_to_list(Epoch),
        "--cursor", integer_to_list(Cursor),
        "--total-batches", integer_to_list(Total)
    ],
    Args = case Attempt of
        0 -> BaseArgs ++ chaos_args(Opts);
        _ -> BaseArgs
    end,
    open_port({spawn_executable, PyBin}, [{args, Args}, exit_status, use_stdio]).

chaos_args(Opts) ->
    A1 = case maps:get(pause_on_cursor, Opts) of
        undefined -> [];
        K -> ["--pause-on-cursor", integer_to_list(K)]
    end,
    A2 = case maps:get(ready_file, Opts) of
        undefined -> [];
        RF -> ["--ready-file", RF]
    end,
    A3 = case maps:get(pause_ms, Opts) of
        undefined -> [];
        Ms -> ["--pause-ms", integer_to_list(Ms)]
    end,
    A1 ++ A2 ++ A3.

await_spine_ready(Port, ExpectedSock, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    await_spine_ready_loop(Port, list_to_binary(ExpectedSock), Deadline).

await_spine_ready_loop(Port, ExpectedSock, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, {eol, <<"READY pid=", Rest/binary>>}}} ->
            case binary:split(Rest, <<" socket=">>) of
                [PidBin, ExpectedSock] ->
                    try
                        {ok, binary_to_integer(PidBin)}
                    catch
                        error:badarg -> {error, {bad_ready_pid, PidBin}}
                    end;
                Other ->
                    {error, {bad_ready_line, Other}}
            end;
        {Port, {data, _}} ->
            await_spine_ready_loop(Port, ExpectedSock, Deadline);
        {Port, {exit_status, Code}} ->
            {error, {spine_exited_before_ready, Code}}
    after Remaining ->
        {error, spine_ready_timeout}
    end.

write_pid_file(undefined, _Pid) ->
    ok;
write_pid_file(Path, Pid) ->
    Dir = filename:dirname(Path),
    ok = filelib:ensure_dir(Path),
    Tmp = filename:join(Dir, ".pyra-spine-pid-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:write_file(Tmp, [integer_to_list(Pid), $\n]),
    ok = file:rename(Tmp, Path).

stop_spine_port(undefined, _OsPid) ->
    ok;
stop_spine_port(Port, OsPid) ->
    send_sigterm(OsPid),
    wait_port_exit(Port).

send_sigterm(OsPid) ->
    Kill = case os:find_executable("kill") of
        false -> "/bin/kill";
        P -> P
    end,
    KPort = open_port(
        {spawn_executable, Kill},
        [{args, ["-TERM", integer_to_list(OsPid)]}, exit_status]
    ),
    receive
        {KPort, {exit_status, _}} -> ok
    after 5000 ->
        catch port_close(KPort),
        ok
    end.

wait_port_exit(Port) ->
    receive
        {Port, {data, _}} -> wait_port_exit(Port);
        {Port, {exit_status, _Code}} -> ok
    after 10000 ->
        catch port_close(Port),
        ok
    end.

frame(Op, Wid, Flags, Epoch, Slot, Cursor, Trace12) ->
    <<Op:8, Wid:8, Flags:16/big, Epoch:64/big, Slot:32/big, Cursor:32/big, Trace12:12/binary>>.

doorbell(SockPath, Frame) ->
    case gen_tcp:connect({local, SockPath}, 0, [binary, {packet, 0}, {active, false}], 5000) of
        {ok, Sock} ->
            try
                ok = gen_tcp:send(Sock, Frame),
                case gen_tcp:recv(Sock, 32, 5000) of
                    {ok, <<Op:8, Wid:8, Flags:16/big, Epoch:64/big, Slot:32/big, Cursor:32/big, Digest:12/binary>>} ->
                        {ok, #{
                            op => Op,
                            worker_id => Wid,
                            flags => Flags,
                            epoch => Epoch,
                            slot_idx => Slot,
                            cursor => Cursor,
                            digest => Digest
                        }};
                    {error, Reason} ->
                        {error, {recv_failed, Reason}}
                end
            after
                gen_tcp:close(Sock)
            end;
        {error, Reason} ->
            {error, {connect_failed, Reason}}
    end.

bytes_to_hex(Bin) ->
    lists:flatten([io_lib:format("~2.16.0b", [B]) || <<B:8>> <= Bin]).
