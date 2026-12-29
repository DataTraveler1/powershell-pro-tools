using PowerShellTools.Common.ServiceManagement.DebuggingContract;
using PowerShellToolsPro.Cmdlets.VSCode;
using System;
using System.Collections.Generic;
using System.Linq;
using System.Management.Automation;
using System.Management.Automation.Host;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;

namespace PowerShellProTools
{
    public static class IntelliSenseManager
    {
        // The legacy bridge keeps its static entry points. New sessions own their
        // scheduler, so a replacement cannot redirect a pending command.
        private static Scheduler _scheduler;

        public static void InvokeCommand(string command) => _scheduler.InvokeCommand(command);

        public static object InvokeCommandWithResult(string command) => _scheduler.InvokeCommandWithResult(command);

        public sealed class Scheduler
        {
            private readonly MethodInfo _invokePSCommandMethod;
            private readonly MethodInfo _legacyInvoke;
            private readonly MethodInfo _enqueue;
            private readonly Runspace _editor;
            private readonly object _internalHost;
            private readonly object _executionOptions;
            private readonly CancellationToken _lifetime;

            // Only the PSES pipeline thread reads or updates these references. A
            // manually abandoned pin must not keep a closed remote session alive.
            private WeakReference _enteredFrame;
            private WeakReference _enteredRunspace;

            internal Scheduler(Runspace runspace, CancellationToken lifetime, bool bindToEditor = false)
            {
                _lifetime = lifetime;
                _editor = runspace;
                var host = runspace.GetType().GetProperty("Host", BindingFlags.Instance | BindingFlags.NonPublic).GetValue(runspace);
                _internalHost = host.GetType().GetField("_internalHost", BindingFlags.Instance | BindingFlags.NonPublic).GetValue(host);
                var type = _internalHost.GetType().Assembly.GetType("Microsoft.PowerShell.EditorServices.Services.PowerShell.Execution.PowerShellExecutionOptions");
                _executionOptions = Activator.CreateInstance(type);
                var methods = _internalHost.GetType().GetMethods(BindingFlags.Instance | BindingFlags.Public);
                if (!bindToEditor)
                {
                    _invokePSCommandMethod = methods.Single(m => m.Name == "ExecutePSCommandAsync" && m.IsGenericMethodDefinition)
                        .MakeGenericMethod(typeof(object));
                    _legacyInvoke = methods.Single(m => m.Name == "ExecutePSCommandAsync" && !m.IsGenericMethodDefinition);
                    return;
                }
                _enqueue = methods.Single(m => m.Name == "ExecuteDelegateAsync" && !m.IsGenericMethodDefinition &&
                    m.GetParameters().Length == 4 && m.GetParameters()[2].ParameterType == typeof(Action<CancellationToken>));
                _invokePSCommandMethod = methods.Single(m => m.Name == "InvokePSCommand" && m.IsGenericMethodDefinition)
                    .MakeGenericMethod(typeof(object));
            }

            public void InvokeCommand(string command)
            {
                if (_legacyInvoke == null)
                {
                    Invoke(command, _lifetime);
                    return;
                }
                var psCommand = new PSCommand().AddScript(command);
                var task = (Task)_legacyInvoke.Invoke(_internalHost, new object[] { psCommand, _lifetime, _executionOptions });
                task.Wait(_lifetime);
            }

            public object InvokeCommandWithResult(string command) => Invoke(command, _lifetime);

            // PSES creates a new CurrentRunspace frame for each push, even when
            // Enter-PSSession reuses the same Runspace object and instance ID.
            private object CurrentFrame(Runspace runspace)
            {
                const BindingFlags flags = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
                try
                {
                    var property = _internalHost.GetType().GetProperty("CurrentRunspace", flags);
                    var frame = property?.GetValue(_internalHost);
                    if (frame == null || frame.GetType().IsValueType ||
                        !ReferenceEquals(frame, property.GetValue(_internalHost)))
                        return null;
                    var active = frame.GetType().GetProperty("Runspace", flags)?.GetValue(frame);
                    return ReferenceEquals(active, runspace) ? frame : null;
                }
                catch (Exception ex) when (ex is AmbiguousMatchException || ex is TargetInvocationException ||
                    ex is MemberAccessException || ex is TargetParameterCountException)
                {
                    return null;
                }
            }

            internal IReadOnlyList<object> Invoke(string command, CancellationToken token) =>
                Invoke(new PSCommand().AddScript(command), token);

            internal IReadOnlyList<object> Invoke(PSCommand psCommand, CancellationToken token,
                string operation = null, CancellationTokenSource pending = null, long expires = 0, Guid? expectedSession = null)
            {
                token.ThrowIfCancellationRequested();
                if (_legacyInvoke != null)
                {
                    var legacy = (Task<IReadOnlyList<object>>)_invokePSCommandMethod.Invoke(_internalHost,
                        new object[] { psCommand, token, _executionOptions });
                    legacy.Wait(token);
                    return legacy.GetAwaiter().GetResult();
                }
                IReadOnlyList<object> result = null;
                // Inspect the actual frame on the PSES pipeline thread before
                // submitting a script. Checking from inside the script is too
                // late when a different runspace was pushed while it waited.
                Action<CancellationToken> run = current =>
                {
                    current.ThrowIfCancellationRequested();
                    var host = (IHostSupportsInteractiveSession)_internalHost;
                    if (host.Runspace.Debugger.InBreakpoint)
                        throw new InvalidOperationException("Wait for PowerShell debugging to finish.");
                    if (pending != null)
                    {
                        if (DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() >= expires)
                            throw new TimeoutException("Editor command expired.");
                        pending.CancelAfter(Timeout.Infinite);
                        token.ThrowIfCancellationRequested();
                    }
                    if (operation == "Exit")
                    {
                        var frame = _enteredFrame?.Target;
                        var entered = _enteredRunspace?.Target;
                        _enteredFrame = null;
                        _enteredRunspace = null;
                        // The user may already have left the pin or entered a
                        // different session while the automatic exit was queued.
                        if (expectedSession.HasValue && !host.IsRunspacePushed && ReferenceEquals(host.Runspace, _editor))
                            return;
                        if (!host.IsRunspacePushed || !host.Runspace.RunspaceIsRemote)
                            throw new InvalidOperationException("No pushed PowerShell session.");
                        if (expectedSession.HasValue && host.Runspace.InstanceId != expectedSession.Value)
                            throw new InvalidOperationException("The active PowerShell session is not the pinned session.");
                        if (expectedSession.HasValue && (frame == null || !ReferenceEquals(entered, host.Runspace) ||
                            !ReferenceEquals(frame, CurrentFrame(host.Runspace))))
                            throw new InvalidOperationException("The pinned session was re-entered or its ownership could not be verified.");
                        token.ThrowIfCancellationRequested();
                        host.PopRunspace();
                        return;
                    }
                    if (!ReferenceEquals(host.Runspace, _editor))
                        throw new InvalidOperationException("Return to the local PowerShell session first.");
                    object localFrame = null;
                    if (operation == "Enter")
                    {
                        _enteredFrame = null;
                        _enteredRunspace = null;
                        localFrame = CurrentFrame(_editor);
                        if (localFrame == null)
                            throw new InvalidOperationException("PowerShell Editor Services cannot identify the current session entry.");
                        token.ThrowIfCancellationRequested();
                    }
                    result = (IReadOnlyList<object>)_invokePSCommandMethod.Invoke(_internalHost,
                        new object[] { psCommand, _executionOptions, current });
                    if (operation == "Enter")
                    {
                        var entered = host.Runspace;
                        if (!host.IsRunspacePushed || entered.InstanceId != expectedSession)
                            throw new InvalidOperationException("PowerShell could not enter the selected session.");
                        // If the child exposes no usable frame, keep the pin visible
                        // but leave exiting the session to an explicit user action.
                        var frame = CurrentFrame(entered);
                        if (frame != null && !ReferenceEquals(frame, localFrame))
                        {
                            _enteredFrame = new WeakReference(frame);
                            _enteredRunspace = new WeakReference(entered);
                        }
                    }
                };
                var task = (Task)_enqueue.Invoke(_internalHost, new object[] { "PowerShell Pro Tools", null, run, token });
                task.Wait(token);
                task.GetAwaiter().GetResult();
                return result;
            }
        }

        public static bool Isv3()
        {
            return AppDomain.CurrentDomain
                    .GetAssemblies()
                    .Any(m => m.GetName().Name.Equals("Microsoft.PowerShell.EditorServices.Hosting", StringComparison.OrdinalIgnoreCase) &&
                    m.GetName().Version >= new Version(3, 0));
        }

        public static void InitV3(int id)
        {
            using (var powerShell = PowerShell.Create())
            {
                powerShell.AddScript($"Get-Runspace -Id {id}");
                var runspace = powerShell.Invoke<Runspace>().FirstOrDefault();

                _scheduler = new Scheduler(runspace, CancellationToken.None);
            }
        }
    }

    public static class CommandQueue
    {
        private static Queue<Command> _commands = new Queue<Command>();

        public static Command GetCommand()
        {
            if (_commands.Any())
            {
                return _commands.Dequeue();
            }

            return null;
        }

        public static object InvokeCommand(string value)
        {
            var command = new Command
            {
                Value = value
            };

            _commands.Enqueue(command);

            return GetResults(command);
        }

        public static void SetResults(object results, Command command)
        {
            command.Results = results;
            command.Completed.Set();
        }

        public static object GetResults(Command command)
        {
            if (!command.Completed.WaitOne(20000))
            {
                throw new Exception("Timed out waiting on runspace scheduler.");
            }
            return command.Results;
        }
    }

    public class Command
    {
        public string Value { get; set; }
        public object Results { get; set; }
        public AutoResetEvent Completed { get; } = new AutoResetEvent(false);
    }
}
