-module(pyra_control_ffi).

%% Thin OTP 28 glue for `pyra_control.gleam` (zero NIFs, zero Hex deps).
%% All protocol framing, CLI parsing, validation, coordinator transitions,
%% verifier chaos cases, and Carat/Lean RLVR cases live in typed Gleam.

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
    start_rlvr_coord/2,
    start_supervise_coord/2,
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
-define(RLVR_NAME, pyra_rlvr_coordinator).
-define(SUPERVISE_NAME, pyra_supervise_coordinator).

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
            after timeout_ms(pyra_control:config_timeout_ms(Cfg)) ->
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

%% Wall-clock supervisor timeout from `--timeout-ms` (0 = Erlang `infinity`).
%% Defaults come from `pyra_control:config_timeout_ms/1`: no timeout for
%% `--mode supervise`, 180000 ms otherwise.
timeout_ms(0) ->
    infinity;
timeout_ms(N) when is_integer(N), N > 0 ->
    N;
timeout_ms(_) ->
    180000.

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

start_rlvr_coord(Cfg, Waiter) ->
    gen_server:start_link({local, ?RLVR_NAME}, ?MODULE, {rlvr, Cfg, Waiter}, []).

start_supervise_coord(Cfg, Waiter) ->
    gen_server:start_link({local, ?SUPERVISE_NAME}, ?MODULE, {supervise, Cfg, Waiter}, []).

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
    SecondSpec = case pyra_control:config_mode_name(Cfg) of
        <<"verifier-chaos">> ->
            #{
                id => pyra_verifier_monitor,
                start => {?MODULE, start_verifier_monitor, [Cfg, Waiter]},
                restart => temporary,
                shutdown => 10000,
                type => worker,
                modules => [?MODULE]
            };
        <<"rlvr">> ->
            #{
                id => pyra_rlvr_coordinator,
                start => {?MODULE, start_rlvr_coord, [Cfg, Waiter]},
                restart => temporary,
                shutdown => 15000,
                type => worker,
                modules => [?MODULE]
            };
        <<"supervise">> ->
            #{
                id => pyra_supervise_coordinator,
                start => {?MODULE, start_supervise_coord, [Cfg, Waiter]},
                restart => temporary,
                shutdown => 15000,
                type => worker,
                modules => [?MODULE]
            };
        _ ->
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
    }};

init({supervise, Cfg, Waiter}) ->
    process_flag(trap_exit, true),
    Info = gen_server:call(?SPINE_NAME, get_info, 10000),
    SpinePid = maps:get(spine_pid, Info),
    InitEpoch = maps:get(initial_epoch, Info),
    self() ! start_supervised_worker,
    {ok, #{
        role => supervise,
        cfg => Cfg,
        waiter => Waiter,
        spine_pid => SpinePid,
        initial_epoch => InitEpoch,
        current_epoch => InitEpoch,
        worker_port => undefined,
        initial_worker_pid => undefined,
        current_worker_pid => undefined,
        restarts => 0,
        stopping => false
    }};

init({rlvr, Cfg, Waiter}) ->
    process_flag(trap_exit, true),
    Info = gen_server:call(?SPINE_NAME, get_info, 10000),
    self() ! start_rlvr_episode,
    {ok, #{
        role => rlvr,
        cfg => Cfg,
        waiter => Waiter,
        spine_pid => maps:get(spine_pid, Info),
        initial_epoch => maps:get(initial_epoch, Info),
        verifier_port => undefined,
        verifier_pid => undefined,
        grader_port => undefined,
        initial_grader_pid => undefined,
        final_grader_pid => undefined,
        grader_restarts => 0,
        carat_valid_passed => 0,
        carat_hostile_rejected => 0,
        lean_valid_passed => 0,
        lean_hostile_rejected => 0,
        rewards => [],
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

%% WorkloadCoordinator info (M2)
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

%% RlvrCoordinator info (M4a 6-plane dual-oracle RLVR mode)
handle_info(start_rlvr_episode, #{role := rlvr, cfg := Cfg} = State) ->
    VerifierBin = binary_to_list(pyra_control:config_verifier_bin(Cfg)),
    GraderBin = binary_to_list(pyra_control:config_grader_bin(Cfg)),
    DatumRoot = binary_to_list(pyra_control:config_datum_root(Cfg)),
    case spawn_verifier(VerifierBin) of
        {error, Reason} ->
            fail_rlvr_and_stop(State, Reason);
        {ok, VPort, VPid} ->
            State1 = State#{verifier_port => VPort, verifier_pid => VPid},
            case spawn_grader(GraderBin, DatumRoot) of
                {error, Reason} ->
                    fail_rlvr_and_stop(State1, Reason);
                {ok, GPort, GPid} ->
                    State2 = State1#{
                        grader_port => GPort,
                        initial_grader_pid => GPid,
                        final_grader_pid => GPid
                    },
                    run_rlvr_pre_chaos(State2)
            end
    end;
handle_info({Port, {data, _}}, #{role := rlvr, verifier_port := Port} = State) ->
    {noreply, State};
handle_info({Port, {data, _}}, #{role := rlvr, grader_port := Port} = State) ->
    {noreply, State};
handle_info({Port, {exit_status, _Code}}, #{role := rlvr, grader_port := Port, stopping := true} = State) ->
    {noreply, State#{grader_port => undefined}};
handle_info({Port, {exit_status, Status}}, #{role := rlvr, grader_port := Port, stopping := false, cfg := Cfg} = State) ->
    Restarts0 = maps:get(grader_restarts, State),
    MaxRestarts = pyra_control:config_max_restarts(Cfg),
    case pyra_control:on_grader_exit(Restarts0, MaxRestarts, Status) of
        {ok, NextRestarts} ->
            handle_rlvr_grader_respawn(State#{
                grader_port => undefined,
                grader_restarts => NextRestarts
            });
        {error, Reason} ->
            fail_rlvr_and_stop(State#{grader_port => undefined}, Reason)
    end;
handle_info({Port, {exit_status, _Code}}, #{role := rlvr, verifier_port := Port, stopping := true} = State) ->
    {noreply, State#{verifier_port => undefined}};
handle_info({Port, {exit_status, Code}}, #{role := rlvr, verifier_port := Port, stopping := false} = State) ->
    fail_rlvr_and_stop(
        State#{verifier_port => undefined},
        iolist_to_binary(io_lib:format("pyra-verifier exited unexpectedly: ~p", [Code]))
    );

%% Generic SuperviseCoordinator info (--mode supervise)
handle_info(start_supervised_worker, #{role := supervise, cfg := Cfg} = State) ->
    Epoch = maps:get(current_epoch, State),
    Restarts = maps:get(restarts, State),
    case spawn_supervised_worker(Cfg, Epoch, Restarts) of
        {ok, Port, OsPid} ->
            ok = write_int_file(pyra_control:config_pid_file(Cfg), OsPid),
            InitPid = case maps:get(initial_worker_pid, State) of
                undefined -> OsPid;
                Existing -> Existing
            end,
            {noreply, State#{
                worker_port => Port,
                initial_worker_pid => InitPid,
                current_worker_pid => OsPid
            }};
        {error, Reason} ->
            fail_supervise_and_stop(State, Reason)
    end;
handle_info({Port, {data, _}}, #{role := supervise, worker_port := Port} = State) ->
    {noreply, State};
handle_info({Port, {exit_status, _Code}}, #{role := supervise, worker_port := Port, stopping := true} = State) ->
    {noreply, State#{worker_port => undefined}};
handle_info({Port, {exit_status, Status}}, #{role := supervise, worker_port := Port, stopping := false, cfg := Cfg} = State) ->
    Restarts0 = maps:get(restarts, State),
    MaxRestarts = pyra_control:config_max_restarts(Cfg),
    State1 = State#{worker_port => undefined},
    case pyra_control:on_supervise_exit(Restarts0, MaxRestarts, Status) of
        supervise_query ->
            finish_supervise_query(State1);
        {supervise_fence_and_respawn, NextRestarts} ->
            handle_supervise_fence_respawn(State1#{restarts => NextRestarts});
        {supervise_fail, Reason} ->
            fail_supervise_and_stop(State1, Reason)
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
terminate(_Reason, #{role := rlvr, stopping := false} = State) ->
    _ = stop_verifier_port(maps:get(verifier_port, State), maps:get(verifier_pid, State)),
    _ = stop_grader_port(maps:get(grader_port, State), maps:get(final_grader_pid, State)),
    ok;
terminate(_Reason, #{role := supervise, worker_port := Port, current_worker_pid := WPid, stopping := false})
        when Port =/= undefined ->
    _ = stop_pid_port(Port, WPid, 5000),
    ok;
terminate(_Reason, _State) ->
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%% -------------------------------------------------------------------------
%% Coordinator action runners (M2 workload & M3 verifier chaos)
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
                    SpinePongOk = ping_spine_ok(),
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

%% -------------------------------------------------------------------------
%% M4a RLVR episode runner (pyra-spine + pyra-verifier + carat-grader + pyra.rlvr)
%% -------------------------------------------------------------------------

run_rlvr_pre_chaos(#{cfg := Cfg, verifier_port := VPort, grader_port := GPort, initial_grader_pid := GPid} = State) ->
    ValidCarat = pyra_control:rlvr_carat_valid_full_case(),
    HostileCarats = pyra_control:rlvr_carat_hostile_cases(),
    case run_carat_cases(GPort, [ValidCarat | HostileCarats], 0, 0, []) of
        {error, Reason} ->
            fail_rlvr_and_stop(State, Reason);
        {ok, CValid, CHostile, CRewards} ->
            ValidLean = pyra_control:verifier_valid_case(),
            HostileLeans = pyra_control:rlvr_lean_hostile_cases(),
            case run_lean_rlvr_cases(VPort, ValidLean, HostileLeans) of
                {error, Reason} ->
                    fail_rlvr_and_stop(State, Reason);
                {ok, LValid, LHostile, LRewards} ->
                    State1 = State#{
                        carat_valid_passed => CValid,
                        carat_hostile_rejected => CHostile,
                        lean_valid_passed => LValid,
                        lean_hostile_rejected => LHostile,
                        rewards => CRewards ++ LRewards
                    },
                    GraderPidFile = pyra_control:config_grader_pid_file(Cfg),
                    case GraderPidFile of
                        <<>> ->
                            finish_rlvr_episode(State1, true);
                        _ ->
                            ok = write_int_file(GraderPidFile, GPid),
                            {noreply, State1}
                    end
            end
    end.

handle_rlvr_grader_respawn(#{cfg := Cfg} = State) ->
    GraderBin = binary_to_list(pyra_control:config_grader_bin(Cfg)),
    DatumRoot = binary_to_list(pyra_control:config_datum_root(Cfg)),
    InitPid = maps:get(initial_grader_pid, State),
    case spawn_grader(GraderBin, DatumRoot) of
        {ok, GPort, FinalPid} when FinalPid =/= InitPid ->
            State1 = State#{grader_port => GPort, final_grader_pid => FinalPid},
            CheckCase = pyra_control:rlvr_carat_valid_check_case(),
            case run_carat_case(GPort, CheckCase) of
                {ok, _Reward} ->
                    finish_rlvr_episode(State1, true);
                {error, Reason} ->
                    fail_rlvr_and_stop(State1, Reason)
            end;
        {ok, GPort, SamePid} ->
            stop_grader_port(GPort, SamePid),
            fail_rlvr_and_stop(State, <<"respawned carat-grader reused initial pid">>);
        {error, Reason} ->
            fail_rlvr_and_stop(State, Reason)
    end.

finish_rlvr_episode(#{cfg := Cfg, waiter := Waiter} = State, PostRespawnCaratOk) ->
    case ping_spine_epoch() of
        {error, Reason} ->
            fail_rlvr_and_stop(State, Reason);
        {ok, ActiveEpoch} ->
            PyBin = binary_to_list(pyra_control:config_python_bin(Cfg)),
            Sock = binary_to_list(pyra_control:config_socket(Cfg)),
            RewardsCsv = lists:join(",", [format_reward(R) || R <- maps:get(rewards, State)]),
            Args = [
                "-m", "pyra.rlvr",
                "--rewards", lists:flatten(RewardsCsv),
                "--socket", Sock,
                "--epoch", integer_to_list(ActiveEpoch),
                "--cursor", "0",
                "--seed-step", "0"
            ],
            case run_rlvr_worker(PyBin, Args, 60000) of
                {error, Reason} ->
                    fail_rlvr_and_stop(State, Reason);
                ok ->
                    case gen_server:call(?SPINE_NAME, {doorbell, pyra_control:query_committed_frame()}, 10000) of
                        {ok, ReplyBytes} ->
                            case pyra_control:decode_frame(ReplyBytes) of
                                {ok, {doorbell_frame, op_ack, _Wid, _Flags, _Ep, Committed, _Cur, DigestBin}}
                                        when Committed =:= 1 ->
                                    ok = stop_verifier_port(maps:get(verifier_port, State), maps:get(verifier_pid, State)),
                                    ok = stop_grader_port(maps:get(grader_port, State), maps:get(final_grader_pid, State)),
                                    ok = gen_server:call(?SPINE_NAME, stop_spine, 15000),
                                    Summary = #{
                                        spine_pid => maps:get(spine_pid, State),
                                        initial_grader_pid => maps:get(initial_grader_pid, State),
                                        final_grader_pid => maps:get(final_grader_pid, State),
                                        grader_restarts => maps:get(grader_restarts, State),
                                        carat_valid_passed => maps:get(carat_valid_passed, State),
                                        carat_hostile_rejected => maps:get(carat_hostile_rejected, State),
                                        lean_valid_passed => maps:get(lean_valid_passed, State),
                                        lean_hostile_rejected => maps:get(lean_hostile_rejected, State),
                                        post_respawn_carat_ok => PostRespawnCaratOk,
                                        spine_pong_ok => true,
                                        rlvr_worker_ok => true,
                                        committed_batches => Committed,
                                        digest_hex => list_to_binary(bytes_to_hex(DigestBin))
                                    },
                                    JsonBin = iolist_to_binary(json:encode(Summary)),
                                    Waiter ! {pyra_done, {ok, JsonBin}},
                                    {stop, normal, State#{
                                        verifier_port => undefined,
                                        grader_port => undefined,
                                        stopping => true
                                    }};
                                Other ->
                                    fail_rlvr_and_stop(State, iolist_to_binary(io_lib:format("RLVR query mismatch: ~p", [Other])))
                            end;
                        {error, Err} ->
                            fail_rlvr_and_stop(State, iolist_to_binary(io_lib:format("RLVR query failed: ~p", [Err])))
                    end
            end
    end.

fail_rlvr_and_stop(#{waiter := Waiter} = State, Reason) ->
    _ = stop_verifier_port(maps:get(verifier_port, State), maps:get(verifier_pid, State)),
    _ = stop_grader_port(maps:get(grader_port, State), maps:get(final_grader_pid, State)),
    _ = catch gen_server:call(?SPINE_NAME, stop_spine, 15000),
    Waiter ! {pyra_done, {error, Reason}},
    {stop, normal, State#{
        verifier_port => undefined,
        grader_port => undefined,
        stopping => true
    }}.

fail_and_stop(#{waiter := Waiter} = State, Reason) ->
    _ = catch gen_server:call(?SPINE_NAME, stop_spine, 15000),
    Waiter ! {pyra_done, {error, Reason}},
    {stop, normal, State#{worker_port => undefined, verifier_port => undefined, stopping => true}}.

%% -------------------------------------------------------------------------
%% Carat grader & Lean verifier OS Port RPC helpers (F4, F7)
%% -------------------------------------------------------------------------

spawn_grader(GraderBin, DatumRoot) ->
    Port = open_port(
        {spawn_executable, GraderBin},
        [{args, ["daemon", "--datum-root", DatumRoot]}, binary, exit_status, use_stdio, {line, 65536}]
    ),
    case erlang:port_info(Port, os_pid) of
        {os_pid, OsPid} ->
            {ok, Port, OsPid};
        undefined ->
            catch port_close(Port),
            {error, <<"failed to obtain carat-grader os_pid">>}
    end.

stop_grader_port(undefined, _GPid) ->
    ok;
stop_grader_port(Port, GPid) ->
    %% carat-grader exits 0 on EOF; send SIGTERM and wait for port exit (F4).
    send_sigterm(GPid),
    _ = wait_port_exit_timeout(Port, 5000),
    ok.

run_carat_cases(_Port, [], ValidCount, HostileCount, RewardsAcc) ->
    {ok, ValidCount, HostileCount, lists:reverse(RewardsAcc)};
run_carat_cases(Port, [Case | Rest], ValidCount, HostileCount, RewardsAcc) ->
    case run_carat_case(Port, Case) of
        {error, Reason} ->
            {error, Reason};
        {ok, Reward} ->
            case pyra_control:carat_case_expect_pass(Case) of
                true -> run_carat_cases(Port, Rest, ValidCount + 1, HostileCount, [Reward | RewardsAcc]);
                false -> run_carat_cases(Port, Rest, ValidCount, HostileCount + 1, [Reward | RewardsAcc])
            end
    end.

run_carat_case(Port, Case) ->
    Id = pyra_control:carat_case_id(Case),
    Mode = pyra_control:carat_case_mode(Case),
    Base0 = #{
        schema => <<"carat.grade.request/1">>,
        id => Id,
        module => pyra_control:carat_case_module(Case),
        datum_header => pyra_control:carat_case_datum_header(Case),
        candidate_c => pyra_control:carat_case_candidate_c(Case),
        mode => Mode,
        timeout_ms => 15000,
        compile_timeout_ms => 60000,
        wasm_fuel => pyra_control:carat_case_wasm_fuel(Case)
    },
    Base1 = maybe_put(reference_c, pyra_control:carat_case_reference_c(Case), Base0),
    Base2 = maybe_put(wasm_test_c, pyra_control:carat_case_wasm_test_c(Case), Base1),
    Req = maybe_put(expected_datum_hash, pyra_control:carat_case_expected_datum_hash(Case), Base2),
    %% Outer timeout 90s to allow cold zig cc (~10s on Darwin, longer on 2-vCPU CI).
    case port_json_rpc(Port, Req, 90000) of
        {error, Reason} ->
            {error, iolist_to_binary([Id, ": ", Reason])};
        {ok, Resp} ->
            ExpectVerdict = pyra_control:carat_case_expect_verdict(Case),
            ExpectPass = pyra_control:carat_case_expect_pass(Case),
            ExpectCode = pyra_control:carat_case_expect_code(Case),
            ExpectAlt = pyra_control:carat_case_expect_alt_code(Case),
            ExpectFuel = pyra_control:carat_case_expect_fuel_exhausted(Case),
            GotVerdict = maps:get(<<"verdict">>, Resp, <<>>),
            GotPass = maps:get(<<"passed">>, Resp, undefined),
            GotReward = maps:get(<<"reward">>, Resp, undefined),
            Diags = maps:get(<<"diagnostics">>, Resp, []),
            WasmMap = maps:get(<<"wasm">>, Resp, #{}),
            GotFuel = maps:get(<<"fuel_exhausted">>, WasmMap, false),
            CodeOk = check_diag_code(Diags, ExpectCode, ExpectAlt),
            RewardOk = case ExpectPass of
                true -> GotReward == 1.0 orelse GotReward == 1;
                false -> GotReward == 0.0 orelse GotReward == 0
            end,
            FuelOk = case ExpectFuel of
                true -> GotFuel =:= true;
                false -> true
            end,
            if
                GotVerdict =:= ExpectVerdict, GotPass =:= ExpectPass, RewardOk, CodeOk, FuelOk ->
                    {ok, case ExpectPass of true -> 1.0; false -> 0.0 end};
                true ->
                    {error, iolist_to_binary(io_lib:format("carat case ~s mismatch: ~p", [Id, Resp]))}
            end
    end.

maybe_put(_Key, <<>>, Map) -> Map;
maybe_put(Key, Val, Map) -> Map#{Key => Val}.

check_diag_code(_Diags, <<>>, _Alt) -> true;
check_diag_code(Diags, Code, Alt) ->
    Codes = [maps:get(<<"code">>, D, <<>>) || D <- Diags, is_map(D)],
    lists:member(Code, Codes) orelse (Alt =/= <<>> andalso lists:member(Alt, Codes)).

run_lean_rlvr_cases(VPort, ValidCase, HostileCases) ->
    case run_verifier_case(VPort, ValidCase) of
        {ok, true} ->
            case run_f2_cases(VPort, HostileCases, 0) of
                {ok, Rejected} ->
                    Rewards = [1.0 | lists:duplicate(Rejected, 0.0)],
                    {ok, 1, Rejected, Rewards};
                {error, Reason} ->
                    {error, Reason}
            end;
        {ok, false} ->
            {error, <<"RLVR valid Lean theorem was rejected">>};
        {error, Reason} ->
            {error, Reason}
    end.

run_rlvr_worker(PyBin, Args, TimeoutMs) ->
    Port = open_port({spawn_executable, PyBin}, [{args, Args}, exit_status, use_stdio]),
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    wait_worker_zero(Port, Deadline).

wait_worker_zero(Port, Deadline) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {Port, {data, _}} -> wait_worker_zero(Port, Deadline);
        {Port, {exit_status, 0}} -> ok;
        {Port, {exit_status, Code}} ->
            {error, iolist_to_binary(io_lib:format("pyra.rlvr exited with status ~p", [Code]))}
    after Remaining ->
        catch port_close(Port),
        {error, <<"pyra.rlvr worker timed out">>}
    end.

format_reward(R) when R >= 1.0 -> "1.0";
format_reward(_) -> "0.0".

%% -------------------------------------------------------------------------
%% Generic --mode supervise helpers
%% -------------------------------------------------------------------------

spawn_supervised_worker(Cfg, Epoch, Restarts) ->
    WorkerBin = binary_to_list(pyra_control:config_worker_bin(Cfg)),
    Args = [binary_to_list(A) || A <- pyra_control:config_worker_args(Cfg)],
    Sock = binary_to_list(pyra_control:config_socket(Cfg)),
    ResumeFlag = case Restarts of 0 -> "0"; _ -> "1" end,
    Env = [
        {"PYRA_SPINE_SOCKET", Sock},
        {"PYRA_EPOCH", integer_to_list(Epoch)},
        {"PYRA_RESUME", ResumeFlag},
        {"PYRA_RESTART_COUNT", integer_to_list(Restarts)}
    ],
    try
        Port = open_port(
            {spawn_executable, WorkerBin},
            [{args, Args}, {env, Env}, binary, exit_status, use_stdio]
        ),
        case erlang:port_info(Port, os_pid) of
            {os_pid, OsPid} ->
                {ok, Port, OsPid};
            undefined ->
                catch port_close(Port),
                {error, <<"supervised worker exited before os_pid could be read">>}
        end
    catch
        error:Reason ->
            {error, iolist_to_binary(io_lib:format("failed to spawn worker ~s: ~p", [WorkerBin, Reason]))}
    end.

handle_supervise_fence_respawn(#{cfg := Cfg} = State) ->
    case gen_server:call(?SPINE_NAME, {doorbell, pyra_control:fence_frame()}, 10000) of
        {ok, ReplyBytes} ->
            case pyra_control:on_supervise_fence_reply(ReplyBytes) of
                {ok, NewEpoch} ->
                    Restarts = maps:get(restarts, State),
                    case spawn_supervised_worker(Cfg, NewEpoch, Restarts) of
                        {ok, Port, OsPid} ->
                            ok = write_int_file(pyra_control:config_pid_file(Cfg), OsPid),
                            {noreply, State#{
                                worker_port => Port,
                                current_worker_pid => OsPid,
                                current_epoch => NewEpoch
                            }};
                        {error, Reason} ->
                            fail_supervise_and_stop(State#{current_epoch => NewEpoch}, Reason)
                    end;
                {error, Msg} ->
                    fail_supervise_and_stop(State, Msg)
            end;
        {error, Err} ->
            fail_supervise_and_stop(State, iolist_to_binary(io_lib:format("supervise fence failed: ~p", [Err])))
    end.

finish_supervise_query(#{waiter := Waiter} = State) ->
    case gen_server:call(?SPINE_NAME, {doorbell, pyra_control:query_committed_frame()}, 10000) of
        {ok, ReplyBytes} ->
            case pyra_control:on_supervise_query_reply(ReplyBytes) of
                {ok, {FinalEpoch, Committed, DigestBin}} ->
                    ok = gen_server:call(?SPINE_NAME, stop_spine, 15000),
                    Summary = #{
                        spine_pid => maps:get(spine_pid, State),
                        initial_worker_pid => maps:get(initial_worker_pid, State),
                        final_worker_pid => maps:get(current_worker_pid, State),
                        initial_epoch => maps:get(initial_epoch, State),
                        final_epoch => FinalEpoch,
                        restarts => maps:get(restarts, State),
                        committed_batches => Committed,
                        digest_hex => list_to_binary(bytes_to_hex(DigestBin))
                    },
                    JsonBin = iolist_to_binary(json:encode(Summary)),
                    Waiter ! {pyra_done, {ok, JsonBin}},
                    {stop, normal, State#{stopping => true}};
                {error, Msg} ->
                    fail_supervise_and_stop(State, Msg)
            end;
        {error, Err} ->
            fail_supervise_and_stop(State, iolist_to_binary(io_lib:format("supervise query failed: ~p", [Err])))
    end.

fail_supervise_and_stop(#{waiter := Waiter} = State, Reason) ->
    catch gen_server:call(?SPINE_NAME, stop_spine, 10000),
    Waiter ! {pyra_done, {error, Reason}},
    {stop, normal, State#{stopping => true}}.

stop_pid_port(undefined, _Pid, _TimeoutMs) -> ok;
stop_pid_port(Port, Pid, TimeoutMs) ->
    catch os:cmd("kill -TERM " ++ integer_to_list(Pid) ++ " 2>/dev/null || true"),
    wait_port_exit_timeout(Port, TimeoutMs),
    catch port_close(Port),
    ok.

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
    case port_json_rpc(Port, #{op => <<"ping">>, id => 1}, 10000) of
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
    case port_json_rpc(Port, #{op => <<"ping">>, id => 2}, 10000) of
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
    case port_json_rpc(Port, Payload, 15000) of
        {ok, #{<<"ok">> := OkBool}} when is_boolean(OkBool) ->
            {ok, OkBool};
        Other ->
            {error, iolist_to_binary(io_lib:format("bad verifier verdict: ~p", [Other]))}
    end.

port_json_rpc(Port, Map, TimeoutMs) ->
    Line = [json:encode(Map), $\n],
    true = port_command(Port, Line),
    Deadline = erlang:monotonic_time(millisecond) + TimeoutMs,
    case recv_port_line(Port, <<>>, Deadline) of
        {ok, RespBin} ->
            try
                {ok, json:decode(RespBin)}
            catch
                _:Err ->
                    {error, iolist_to_binary(io_lib:format("JSON decode failed: ~p", [Err]))}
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

ping_spine_ok() ->
    case ping_spine_epoch() of
        {ok, _} -> true;
        _ -> false
    end.

ping_spine_epoch() ->
    case gen_server:call(?SPINE_NAME, {doorbell, pyra_control:ping_frame()}, 10000) of
        {ok, ReplyBytes} ->
            pyra_control:on_ping_reply(ReplyBytes);
        {error, Err} ->
            {error, iolist_to_binary(io_lib:format("spine ping failed: ~p", [Err]))}
    end.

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
