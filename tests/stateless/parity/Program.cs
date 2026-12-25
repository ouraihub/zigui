using System.Diagnostics;
using Stateless;

var expected = new List<string>();
foreach (var mode in new[] { FiringMode.Queued, FiringMode.Immediate })
{
    var trace = new List<string>();
    var state = "a";
    var m = new StateMachine<string, string>(() => state, s => {
        state = s;
        trace.Add("write:" + s);
    }, mode);
    m.Configure("root")
        .OnActivate(() => trace.Add("+root"))
        .OnDeactivate(() => trace.Add("-root"))
        .OnExit(() => trace.Add("exit:root"));
    m.Configure("a").SubstateOf("root")
        .OnActivate(() => trace.Add("+a"))
        .OnDeactivate(() => trace.Add("-a"))
        .OnExit(() => trace.Add("exit:a"))
        .Permit("go", "b");
    m.Configure("b").SubstateOf("root")
        .OnEntry(() => trace.Add("enter:b"))
        .OnEntryFrom("go", () => {
            m.Fire("finish");
            trace.Add("after:" + state);
        })
        .OnEntryFrom("other", () => trace.Add("wrong"))
        .OnExit(() => trace.Add("exit:b"))
        .Permit("finish", "c");
    m.Configure("c").OnEntry(() => trace.Add("enter:c"));
    m.OnTransitioned(t => trace.Add("to:" + t.Destination));
    m.OnTransitionCompleted(t => trace.Add("done:" + t.Destination));
    m.Activate();
    m.Activate();
    m.Deactivate();
    m.Fire("go");
    expected.Add(mode + " " + string.Join(" ", trace) + " final:" + m.State);
}

foreach (var reentry in new[] { false, true })
{
    var trace = new List<string>();
    var state = reentry ? "leaf" : "off";
    var m = new StateMachine<string, string>(() => state, s => {
        state = s;
        trace.Add("write:" + s);
    });
    void Mark(string phase, StateMachine<string, string>.Transition t) =>
        trace.Add($"{phase}:{t.Source}>{t.Destination}@{state}");
    m.Configure("off").Permit("start", "group");
    m.Configure("group").OnEntry(t => Mark("enter", t)).OnExit(t => Mark("exit", t))
        .PermitReentry("restart");
    m.Configure("sub").SubstateOf("group").OnEntry(t => Mark("enter", t))
        .OnExit(t => Mark("exit", t));
    m.Configure("leaf").SubstateOf("sub").OnEntry(t => Mark("enter", t))
        .OnExit(t => Mark("exit", t));
    if (!reentry) {
        m.Configure("group").InitialTransition("sub");
        m.Configure("sub").InitialTransition("leaf");
    }
    m.OnTransitioned(t => Mark("to", t));
    m.OnTransitionCompleted(t => Mark("done", t));
    m.Fire(reentry ? "restart" : "start");
    expected.Add((reentry ? "reentry" : "initial") + " " + string.Join(" ", trace) + " final:" + state);
}

foreach (var fail in new[] { "none", "guard", "exit", "entry", "completed" })
{
    var trace = new List<string>();
    var m = new StateMachine<string, string>("a");
    async Task Step(string name) {
        await Task.Yield();
        trace.Add(name + ":" + m.State);
        if (name == fail) throw new ApplicationException(name);
    }
    m.Configure("a")
        .OnActivateAsync(() => Step("activate"))
        .PermitIfAsync("go", "b", async () => { await Step("guard"); return true; })
        .OnExitAsync(() => Step("exit"));
    m.Configure("b")
        .OnEntry(() => trace.Add("first"))
        .OnEntryFromAsync("go", () => Step("entry"))
        .OnEntry(() => trace.Add("last"))
        .InternalTransitionAsync("audit", () => Step("audit"))
        .OnDeactivateAsync(() => Step("deactivate"));
    m.OnTransitionedAsync(_ => Step("transitioned"));
    m.OnTransitioned(_ => trace.Add("sync"));
    m.OnTransitionCompletedAsync(_ => Step("completed"));
    try {
        await m.ActivateAsync();
        await m.FireAsync("go");
        await m.FireAsync("audit");
        await m.DeactivateAsync();
    } catch (ApplicationException ex) when (ex.Message == fail) {
        trace.Add("failed");
    }
    expected.Add(fail + " " + string.Join(" ", trace) + " final:" + m.State);
}

{
    var m = new StateMachine<string, string>("A");
    m.Configure("A").PermitIfAsync("X", "C", () => Task.FromResult(true))
        .PermitIf("X", "B", () => true);
    await m.FireAsync("X");
    expected.Add("mixed:" + m.State);
}
{
    var count = 0;
    var m = new StateMachine<string, string>("A");
    m.Configure("A").Permit("X", "B");
    m.OnTransitioned(_ => count++);
    m.OnTransitionedAsync(_ => { count += 10; return Task.CompletedTask; });
    try { m.Fire("X"); throw new Exception("Expected async subscriber rejection"); }
    catch (InvalidOperationException) { expected.Add($"rejected:{m.State}:{count}"); }
}
{
    var count = 0;
    var m = new StateMachine<string, string>("A");
    m.Configure("A").PermitDynamicAsync("X", () => Task.FromResult("B"));
    m.Configure("B").OnEntryAsync(() => { count += 10; return Task.CompletedTask; });
    m.OnTransitionCompleted(_ => count++);
    m.Fire("X");
    expected.Add($"dynamic:{m.State}:{count}");
}
{
    var m = new StateMachine<string, string>("A");
    m.Configure("A").PermitIf("X", "B",
        new Tuple<Func<bool>, string>(() => false, "one"),
        new Tuple<Func<bool>, string>(() => false, "two"));
    m.CanFire("X", out var unmet);
    expected.Add("blocked:" + string.Join(":", unmet));
}
{
    var m = new StateMachine<string, string>("A");
    m.Configure("A").Ignore("Y").PermitIf("X", "B", () => true, "allowed");
    m.Configure("B").OnEntryFrom("X", () => { }, "entered");
    var info = m.GetInfo();
    expected.Add("DOT:" + Stateless.Graph.UmlDotGraph.Format(info).ReplaceLineEndings("|"));
    expected.Add("Mermaid:" + Stateless.Graph.MermaidGraph.Format(info,
        Stateless.Graph.MermaidGraphDirection.LeftToRight).ReplaceLineEndings("|"));
}

var start = new ProcessStartInfo(args.Single()) { UseShellExecute = false, RedirectStandardOutput = true };
using var zig = Process.Start(start) ?? throw new Exception("Could not start Zig consumer");
var actual = new List<string>();
while (await zig.StandardOutput.ReadLineAsync() is string line) actual.Add(line);
await zig.WaitForExitAsync();
if (zig.ExitCode != 0) throw new Exception($"Zig consumer exited with {zig.ExitCode}");
if (!expected.SequenceEqual(actual)) {
    for (var i = 0; i < Math.Max(expected.Count, actual.Count); i++) {
        if (expected.ElementAtOrDefault(i) == actual.ElementAtOrDefault(i)) continue;
        Console.Error.WriteLine($".NET: {expected.ElementAtOrDefault(i)}\n Zig: {actual.ElementAtOrDefault(i)}");
    }
    return 1;
}
Console.WriteLine($"Stateless 5.21.0 / Zig: {expected.Count} identical traces");
return 0;
