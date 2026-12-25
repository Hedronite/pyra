-module(pyra_control_ffi).

%% Thin OTP 28 glue for `pyra_control.gleam` (zero NIFs, zero Hex deps).
%% All protocol framing, CLI parsing, validation, coordinator transitions, and
%% verifier chaos case definitions live in typed Gleam (`pyra_control`).

-export([
    get_plain_args/0,
    parse_int/1,
    int_to_string/1,
    string_byte_size/1,
    resolve_bin/3,
    run_supervisor/1,
    print_stderr/1,
    halt_code/1,
    start_spine_monitor/1,
    start_workload_coord/2,
    start_verifier_monitor/2,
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
-define(VERIFIER_NAME, pyra_verifier_monitor).

%% -------------------------------------------------------------------------
%% Primitives called by Gleam
%% -------------------------------------------------------------------------

get_plain_args() ->
    [unicode:characters_to_binary(A) || A <- init:get_plain_arguments()].

parse_int(Bin) ->
    try
        {ok, binary_to_integer(Bin)}
    catch
        error:badarg ->
            {error, iolist_to_binary(["invalid integer: ", Bin])}
    end.

int_to_string(N) ->
    integer_to_binary(N).

string_byte_size(Bin) ->
    erlang:byte_size(Bin).

resolve_bin({some_str, Path}, _EnvVar, _Fallback) when byte_size(Path) > 0 ->
    {ok, Path};
resolve_bin(_Opt, EnvVarBin, FallbackBin) ->
    EnvVar = binary_to_list(EnvVarBin),
    Fallback = binary_to_list(FallbackBin),
    case os:getenv(EnvVar) of
        P when is_list(P), P =/= "" ->
            {ok, unicode:characters_to_binary(P)};
        _ ->
            case os:find_executable(Fallback) of
                false ->
                    {error, iolist_to_binary(["could not resolve ", FallbackBin])};
                Path ->
                    {ok, unicode:characters_to_binary(Path)}
            end
    end.

print_stderr(Msg) ->
    io:format(standard_error, "~s~n", [Msg]),
    nil.

halt_code(Code) ->
    erlang:halt(Code, [{flush, true}]),
    Code.

%% -------------------------------------------------------------------------
%% Root OTP 28 supervisor (rest_for_one)
%% -------------------------------------------------------------------------

run_supervisor(Cfg) ->
    Self = self(),
    case supervisor:start_link({local, ?SUP_NAME}, ?MODULE, {sup, Cfg, Self}) of
        {ok, SupPid} ->
            unlink(SupPid),
            MonRef = erlang:monitor(process, SupPid),
            receive
                {pyra_done, {ok, JsonBin}} ->
                    stop_supervisor(SupPid, MonRef),
                    io:put_chars(standard_io, [JsonBin, $\n]),
                    erlang:halt(0, [{flush, true}]),
                    0;
                {pyra_done, {error, Reason}} ->
                    stop_supervisor(SupPid, MonRef),
                    io:format(standard_error, "pyra-control failed: ~s~n", [Reason]),
                    erlang:halt(1, [{flush, true}]),
                    1;
                {'DOWN', MonRef, process, SupPid, Reason} ->
                    io:format(standard_error, "pyra-control supervisor exited: ~p~n", [Reason]),
                    erlang:halt(1, [{flush, true}]),
                    1
            after 120000 ->
                stop_supervisor(SupPid, MonRef),
                io:format(standard_error, "pyra-control timed out~n", []),
                erlang:halt(1, [{flush, true}]),
                1
            end;
        {error, Reason} ->
            io:format(standard_error, "pyra-control failed to start supervisor: ~p~n", [Reason]),
            erlang:halt(1, [{flush, true}]),
            1
    end.

stop_supervisor(SupPid, MonRef) ->
    catch exit(SupPid, shutdown),
    receive
        {'DOWN', MonRef, process, SupPid, _Reason} ->
            ok
    after 5000 ->
        erlang:demonitor(MonRef, [flush]),
        ok
    end.

start_spine_monitor(Cfg) ->
    gen_server:start_link({local, ?SPINE_NAME}, ?MODULE, {spine, Cfg}, []).

start_workload_coord(Cfg, Waiter) ->
    gen_server:start_link({local, ?COORD_NAME}, ?MODULE, {coord, Cfg, Waiter}, []).

start_verifier_monitor(Cfg, Waiter) ->
    gen_server:start_link({local, ?VERIFIER_NAME}, ?MODULE, {verifier, Cfg, Waiter}, []).

%% -------------------------------------------------------------------------
%% Combined OTP callbacks (tagged init/1 for supervisor & gen_server roles)
%% -------------------------------------------------------------------------

init({sup, Cfg, Waiter}) ->
    SupFlags = #{
        strategy => rest_for_one,
        intensity => 10,
        period => 60
    },
    SpineSpec = #{
        id => pyra_spine_monitor,
        start => {?MODULE, start_spine_monitor, [Cfg]},
        restart => permanent,
        shutdown => 10000,
        type => worker,
        modules => [?MODULE]
    },
    SecondSpec = case pyra_control:config_is_verifier_chaos(Cfg) of
        true ->
            #{
                id => pyra_verifier_monitor,
                start => {?MODULE, start_verifier_monitor, [Cfg, Waiter]},
                restart => temporary,
                shutdown => 10000,
                type => worker,
                modules => [?MODULE]
            };
        false ->
            #{
                id => pyra_workload_coordinator,
                start => {?MODULE, start_workload_coord, [Cfg, Waiter]},
                restart => temporary,
                shutdown => 10000,
                type => worker,
                modules => [?MODULE]
            }
    end,
    {ok, {SupFlags, [SpineSpec, SecondSpec]}};

init({spine, Cfg}) ->
    process_flag(trap_exit, true),
    SpineBin = binary_to_list(pyra_control:config_spine_bin(Cfg)),
    SockBin = pyra_control:config_socket(Cfg),
    Sock = binary_to_list(SockBin),
    PidFile = pyra_control:config_spine_pid_file(Cfg),
    Port = open_port(
        {spawn_executable, SpineBin},
        [{args, ["--socket", Sock]}, binary, exit_status, use_stdio, {line, 65536}]
    ),
    case await_spine_ready(Port, SockBin, 10000) of
        {ok, SpinePid} ->
            ok = write_int_file(PidFile, SpinePid),
            case doorbell_raw(Sock, pyra_control:ping_frame()) of
                {ok, ReplyBytes} ->
                    case pyra_control:on_ping_reply(ReplyBytes) of
                        {ok, InitEpoch} ->
                            {ok, #{
                                role => spine,
                                port => Port,
                                socket => Sock,
                                spine_pid => SpinePid,
                                initial_epoch => InitEpoch,
                                stopping => false
                            }};
                        {error, Msg} ->
                            stop_spine_port(Port, SpinePid),
                            {stop, {ping_rejected, Msg}}
                    end;
                {error, Reason} ->
                    stop_spine_port(Port, SpinePid),
                    {stop, {ping_failed, Reason}}
            end;
        {error, Reason} ->
            catch port_close(Port),
            {stop, Reason}
    end;

init({coord, Cfg, Waiter}) ->
    Info = gen_server:call(?SPINE_NAME, get_info, 10000),
    GState = pyra_control:new_coord_state(
        Cfg,
        maps:get(spine_pid, Info),
        maps:get(initial_epoch, Info)
    ),
    self() ! spawn_worker,
    {ok, #{
        role => coord,
        cfg => Cfg,
        waiter => Waiter,
        gstate => GState,
        worker_port => undefined
    }};

init({verifier, Cfg, Waiter}) ->
    process_flag(trap_exit, true),
    Info = gen_server:call(?SPINE_NAME, get_info, 10000),
    SpinePid = maps:get(spine_pid, Info),
    self() ! start_verifier_pre,
    {ok, #{
        role => verifier,
        cfg => Cfg,
        waiter => Waiter,
        spine_pid => SpinePid,
        verifier_port => undefined,
        initial_verifier_pid => undefined,
        current_verifier_pid => undefined,
        restarts => 0,
        pre_kill_valid_ok => false,
        pre_kill_f2_rejected => 0,
        stopping => false
    }}.

%% SpineMonitor calls
handle_call(get_info, _From, #{role := spine} = State) ->
    Info = #{
        spine_pid => maps:get(spine_pid, State),
        initial_epoch => maps:get(initial_epoch, State)
    },
    {reply, Info, State};
handle_call({doorbell, FrameBytes}, _From, #{role := spine, socket := Sock} = State) ->
    {reply, doorbell_raw(Sock, FrameBytes), State};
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
handle_info(spawn_worker, #{role := coord, cfg := Cfg, gstate := GState} = State) ->
    PyBin = binary_to_list(pyra_control:config_python_bin(Cfg)),
    Args = [binary_to_list(A) || A <- pyra_control:worker_args(GState)],
    Port = open_port({spawn_executable, PyBin}, [{args, Args}, exit_status, use_stdio]),
    {noreply, State#{worker_port => Port}};
handle_info({Port, {data, _}}, #{role := coord, worker_port := Port} = State) ->
    {noreply, State};
handle_info({Port, {exit_status, Status}}, #{role := coord, worker_port := Port, gstate := GState} = State) ->
    case pyra_control:on_worker_exit(GState, Status) of
        decision_query ->
            handle_query(State);
        {decision_fence, NextState} ->
            handle_fence(State#{gstate => NextState, worker_port => undefined});
        {decision_fail, Reason} ->
            fail_and_stop(State, Reason)
    end;

%% VerifierMonitor info (M3 fault-isolation chaos mode)
handle_info(start_verifier_pre, #{role := verifier, cfg := Cfg} = State) ->
    VerifierBin = binary_to_list(pyra_control:config_verifier_bin(Cfg)),
    case spawn_verifier(VerifierBin) of
        {ok, Port, InitPid} ->
            case run_pre_kill_checks(Port, InitPid) of
                {ok, ValidOk, F2Rejected} ->
                    PidFile = pyra_control:config_verifier_pid_file(Cfg),
                    ok = write_int_file(PidFile, InitPid),
                    {noreply, State#{
                        verifier_port => Port,
                        initial_verifier_pid => InitPid,
                        current_verifier_pid => InitPid,
                        pre_kill_valid_ok => ValidOk,
                        pre_kill_f2_rejected => F2Rejected
                    }};
                {error, Reason} ->
                    stop_verifier_port(Port, InitPid),
                    fail_and_stop(State, Reason)
            end;
        {error, Reason} ->
            fail_and_stop(State, Reason)
    end;
handle_info({Port, {data, _}}, #{role := verifier, verifier_port := Port} = State) ->
    {noreply, State};
handle_info({Port, {exit_status, _Code}}, #{role := verifier, verifier_port := Port, stopping := true} = State) ->
    {noreply, State#{verifier_port => undefined}};
handle_info({Port, {exit_status, Status}}, #{role := verifier, verifier_port := Port, stopping := false, cfg := Cfg} = State) ->
    Restarts0 = maps:get(restarts, State),
    MaxRestarts = pyra_control:config_max_restarts(Cfg),
    case pyra_control:on_verifier_exit(Restarts0, MaxRestarts, Status) of
        {ok, NextRestarts} ->
            handle_verifier_respawn(State#{
                verifier_port => undefined,
                restarts => NextRestarts
            });
        {error, Reason} ->
            fail_and_stop(State#{verifier_port => undefined}, Reason)
    end;

handle_info(_Msg, State) ->
    {noreply, State}.

terminate(_Reason, #{role := spine, port := Port, spine_pid := SpinePid, stopping := false})
        when Port =/= undefined ->
    _ = stop_spine_port(Port, SpinePid),
    ok;
terminate(_Reason, #{role := verifier, verifier_port := Port, current_verifier_pid := VPid, stopping := false})
        when Port =/= undefined ->
    _ = stop_verifier_port(Port, VPid),
    ok;
terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% -------------------------------------------------------------------------
%% Coordinator action runners (driven by Gleam decisions)
%% -------------------------------------------------------------------------

handle_query(#{gstate := GState, waiter := Waiter} = State) ->
    case gen_server:call(?SPINE_NAME, {doorbell, pyra_control:query_committed_frame()}, 10000) of
        {ok, ReplyBytes} ->
            case pyra_control:on_query_reply(GState, ReplyBytes) of
                {decision_complete, {run_summary, SpinePid, InitEp, FinalEp, Restarts, Committed, DigestBin}} ->
                    ok = gen_server:call(?SPINE_NAME, stop_spine, 15000),
                    Summary = #{
                        spine_pid => SpinePid,
                        initial_epoch => InitEp,
                        final_epoch => FinalEp,
                        restarts => Restarts,
                        committed_batches => Committed,
                        digest_hex => list_to_binary(bytes_to_hex(DigestBin))
                    },
                    JsonBin = iolist_to_binary(json:encode(Summary)),
                    Waiter ! {pyra_done, {ok, JsonBin}},
                    {stop, normal, State#{worker_port => undefined}};
                {decision_fail, Reason} ->
                    fail_and_stop(State, Reason)
            end;
        {error, Err} ->
            fail_and_stop(State, iolist_to_binary(io_lib:format("query failed: ~p", [Err])))
    end.

handle_fence(#{cfg := Cfg, gstate := GState} = State) ->
    case gen_server:call(?SPINE_NAME, {doorbell, pyra_control:fence_frame()}, 10000) of
        {ok, ReplyBytes} ->
            case pyra_control:on_fence_reply(GState, ReplyBytes) of
                {decision_respawn, NextState} ->
                    NewEpoch = pyra_control:state_current_epoch(NextState),
                    FencedFile = pyra_control:config_fenced_file(Cfg),
                    ReleaseFile = pyra_control:config_release_file(Cfg),
                    ok = write_int_file(FencedFile, NewEpoch),
                    case wait_for_release_file(ReleaseFile, 15000) of
                        ok ->
                            self() ! spawn_worker,
                            {noreply, State#{gstate => NextState}};
                        {error, Reason} ->
                            fail_and_stop(State, Reason)
                    end;
                {decision_fail, Reason} ->
                    fail_and_stop(State, Reason)
            end;
        {error, Err} ->
            fail_and_stop(State, iolist_to_binary(io_lib:format("fence failed: ~p", [Err])))
    end.

handle_verifier_respawn(#{cfg := Cfg, waiter := Waiter} = State) ->
    VerifierBin = binary_to_list(pyra_control:config_verifier_bin(Cfg)),
    InitPid = maps:get(initial_verifier_pid, State),
    case spawn_verifier(VerifierBin) of
        {ok, Port, FinalPid} when FinalPid =/= InitPid ->
            case run_post_respawn_checks(Port, FinalPid) of
                {ok, ValidOk, SorryRejected} ->
                    SpinePongOk = case gen_server:call(?SPINE_NAME, {doorbell, pyra_control:ping_frame()}, 10000) of
                        {ok, ReplyBytes} ->
                            case pyra_control:on_ping_reply(ReplyBytes) of
                                {ok, _Ep} -> true;
                                _ -> false
                            end;
                        _ -> false
                    end,
                    ok = stop_verifier_port(Port, FinalPid),
                    ok = gen_server:call(?SPINE_NAME, stop_spine, 15000),
                    Summary = #{
                        spine_pid => maps:get(spine_pid, State),
                        initial_verifier_pid => InitPid,
                        final_verifier_pid => FinalPid,
                        verifier_restarts => maps:get(restarts, State),
                        pre_kill_valid_ok => maps:get(pre_kill_valid_ok, State),
                        pre_kill_f2_rejected => maps:get(pre_kill_f2_rejected, State),
                        post_respawn_valid_ok => ValidOk,
                        post_respawn_sorry_rejected => SorryRejected,
                        spine_pong_ok => SpinePongOk
                    },
                    JsonBin = iolist_to_binary(json:encode(Summary)),
                    Waiter ! {pyra_done, {ok, JsonBin}},
                    {stop, normal, State#{
                        verifier_port => undefined,
                        current_verifier_pid => FinalPid,
                        stopping => true
                    }};
                {error, Reason} ->
                    stop_verifier_port(Port, FinalPid),
                    fail_and_stop(State, Reason)
            end;
        {ok, Port, SamePid} ->
            stop_verifier_port(Port, SamePid),
            fail_and_stop(State, <<"respawned verifier reused initial pid">>);
        {error, Reason} ->
            fail_and_stop(State, Reason)
    end.

fail_and_stop(#{waiter := Waiter} = State, Reason) ->
    _ = catch gen_server:call(?SPINE_NAME, stop_spine, 15000),
    Waiter ! {pyra_done, {error, Reason}},
    {stop, normal, State#{worker_port => undefined, verifier_port => undefined, stopping => true}}.

%% -------------------------------------------------------------------------
%% Verifier OS Port & NDJSON helpers (with {noeol, Chunk} accumulation — F7)
%% -------------------------------------------------------------------------

spawn_verifier(VerifierBin) ->
    Port = open_port(
        {spawn_executable, VerifierBin},
        [binary, exit_status, use_stdio, {line, 65536}]
    ),
    case await_verifier_ready(Port, 15000) of
        {ok, VPid} ->
            {ok, Port, VPid};
        {error, Reason} ->
            catch port_close(Port),
            {error, Reason}
    end.

await_verifier_ready(Port, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    await_verifier_ready_loop(Port, Deadline).

await_verifier_ready_loop(Port, Deadline) ->
    case recv_port_line(Port, <<>>, Deadline) of
        {ok, <<"READY pid=", Rest/binary>>} ->
            case binary:split(Rest, <<" lean=">>) of
                [PidBin, _LeanVer] ->
                    try
                        {ok, binary_to_integer(PidBin)}
                    catch
                        error:badarg -> {error, iolist_to_binary(["bad verifier pid: ", PidBin])}
                    end;
                _ ->
                    {error, iolist_to_binary(["bad verifier ready line: ", Rest])}
            end;
        {ok, _Other} ->
            await_verifier_ready_loop(Port, Deadline);
        {error, Reason} ->
            {error, Reason}
    end.

run_pre_kill_checks(Port, ExpectedPid) ->
    case verifier_rpc(Port, #{op => <<"ping">>, id => 1}, 10000) of
        {ok, #{<<"ok">> := true, <<"op">> := <<"pong">>, <<"pid">> := ExpectedPid}} ->
            case run_verifier_case(Port, pyra_control:verifier_valid_case()) of
                {ok, true} ->
                    case run_f2_cases(Port, pyra_control:verifier_f2_cases(), 0) of
                        {ok, Rejected} -> {ok, true, Rejected};
                        {error, Reason} -> {error, Reason}
                    end;
                {ok, false} ->
                    {error, <<"pre-kill valid theorem was rejected">>};
                {error, Reason} ->
                    {error, Reason}
            end;
        Other ->
            {error, iolist_to_binary(io_lib:format("pre-kill verifier ping failed: ~p", [Other]))}
    end.

run_post_respawn_checks(Port, ExpectedPid) ->
    case verifier_rpc(Port, #{op => <<"ping">>, id => 2}, 10000) of
        {ok, #{<<"ok">> := true, <<"op">> := <<"pong">>, <<"pid">> := ExpectedPid}} ->
            case run_verifier_case(Port, pyra_control:verifier_valid_case()) of
                {ok, true} ->
                    case run_verifier_case(Port, pyra_control:verifier_sorry_case()) of
                        {ok, false} -> {ok, true, true};
                        {ok, true} -> {error, <<"post-respawn sorry theorem unexpectedly passed">>};
                        {error, Reason} -> {error, Reason}
                    end;
                {ok, false} ->
                    {error, <<"post-respawn valid theorem was rejected">>};
                {error, Reason} ->
                    {error, Reason}
            end;
        Other ->
            {error, iolist_to_binary(io_lib:format("post-respawn verifier ping failed: ~p", [Other]))}
    end.

run_f2_cases(_Port, [], Count) ->
    {ok, Count};
run_f2_cases(Port, [Case | Rest], Count) ->
    case run_verifier_case(Port, Case) of
        {ok, false} ->
            run_f2_cases(Port, Rest, Count + 1);
        {ok, true} ->
            Name = pyra_control:case_name(Case),
            {error, iolist_to_binary(["F2 case unexpectedly passed: ", Name])};
        {error, Reason} ->
            {error, Reason}
    end.

run_verifier_case(Port, Case) ->
    Payload = #{
        op => <<"check_source">>,
        id => pyra_control:case_id(Case),
        name => pyra_control:case_name(Case),
        code => pyra_control:case_code(Case)
    },
    case verifier_rpc(Port, Payload, 15000) of
        {ok, #{<<"ok">> := OkBool}} when is_boolean(OkBool) ->
            {ok, OkBool};
        Other ->
            {error, iolist_to_binary(io_lib:format("bad verifier verdict: ~p", [Other]))}
    end.

verifier_rpc(Port, Map, TimeoutMs) ->
    Line = [json:encode(Map), $\n],
    true = port_command(Port, Line),
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    case recv_port_line(Port, <<>>, Deadline) of
        {ok, RespBin} ->
            try
                {ok, json:decode(RespBin)}
            catch
                _:Err ->
                    {error, iolist_to_binary(io_lib:format("verifier JSON decode failed: ~p", [Err]))}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

stop_verifier_port(undefined, _VPid) ->
    ok;
stop_verifier_port(Port, VPid) ->
    _ = catch port_command(Port, [json:encode(#{op => <<"shutdown">>, id => 999}), $\n]),
    case wait_port_exit_timeout(Port, 3000) of
        ok -> ok;
        timeout ->
            send_sigterm(VPid),
            wait_port_exit(Port)
    end.

%% Accumulate {noeol, Chunk} fragments until {eol, Tail} arrives (F7).
recv_port_line(Port, Acc, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, {noeol, Chunk}}} ->
            recv_port_line(Port, <<Acc/binary, Chunk/binary>>, Deadline);
        {Port, {data, {eol, Tail}}} ->
            {ok, <<Acc/binary, Tail/binary>>};
        {Port, {exit_status, Code}} ->
            {error, iolist_to_binary(io_lib:format("port exited with status ~p", [Code]))}
    after Remaining ->
        {error, <<"port line read timeout">>}
    end.

%% -------------------------------------------------------------------------
%% Thin OS/network/file helpers
%% -------------------------------------------------------------------------

await_spine_ready(Port, ExpectedSockBin, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    await_spine_ready_loop(Port, ExpectedSockBin, Deadline).

await_spine_ready_loop(Port, ExpectedSockBin, Deadline) ->
    case recv_port_line(Port, <<>>, Deadline) of
        {ok, <<"READY pid=", Rest/binary>>} ->
            case binary:split(Rest, <<" socket=">>) of
                [PidBin, ExpectedSockBin] ->
                    try
                        {ok, binary_to_integer(PidBin)}
                    catch
                        error:badarg -> {error, {bad_ready_pid, PidBin}}
                    end;
                Other ->
                    {error, {bad_ready_line, Other}}
            end;
        {ok, _Other} ->
            await_spine_ready_loop(Port, ExpectedSockBin, Deadline);
        {error, Reason} ->
            {error, Reason}
    end.

write_int_file(<<>>, _Val) ->
    ok;
write_int_file(PathBin, Val) ->
    Path = binary_to_list(PathBin),
    Dir = filename:dirname(Path),
    ok = filelib:ensure_dir(Path),
    Tmp = filename:join(Dir, ".pyra-tmp-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:write_file(Tmp, [integer_to_list(Val), $\n]),
    ok = file:rename(Tmp, Path).

wait_for_release_file(<<>>, _TimeoutMs) ->
    ok;
wait_for_release_file(PathBin, TimeoutMs) ->
    Path = binary_to_list(PathBin),
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_for_release_loop(Path, Deadline).

wait_for_release_loop(Path, Deadline) ->
    case filelib:is_file(Path) of
        true ->
            ok;
        false ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true ->
                    {error, iolist_to_binary(["timed out waiting for --release-file: ", Path])};
                false ->
                    timer:sleep(10),
                    wait_for_release_loop(Path, Deadline)
            end
    end.

stop_spine_port(undefined, _OsPid) ->
    ok;
stop_spine_port(Port, OsPid) ->
    send_sigterm(OsPid),
    wait_port_exit(Port).

send_sigterm(undefined) ->
    ok;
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
    _ = wait_port_exit_timeout(Port, 10000),
    ok.

wait_port_exit_timeout(Port, TimeoutMs) ->
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_port_exit_loop(Port, Deadline).

wait_port_exit_loop(Port, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, _}} -> wait_port_exit_loop(Port, Deadline);
        {Port, {exit_status, _Code}} -> ok
    after Remaining ->
        catch port_close(Port),
        timeout
    end.

doorbell_raw(SockPath, FrameBytes) ->
    case gen_tcp:connect({local, SockPath}, 0, [binary, {packet, 0}, {active, false}], 5000) of
        {ok, Sock} ->
            try
                ok = gen_tcp:send(Sock, FrameBytes),
                case gen_tcp:recv(Sock, 32, 5000) of
                    {ok, ReplyBytes} -> {ok, ReplyBytes};
                    {error, Reason} -> {error, {recv_failed, Reason}}
                end
            after
                gen_tcp:close(Sock)
            end;
        {error, Reason} ->
            {error, {connect_failed, Reason}}
    end.

bytes_to_hex(Bin) ->
    lists:flatten([io_lib:format("~2.16.0b", [B]) || <<B:8>> <= Bin]).
