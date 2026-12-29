// Disposable runner observer loaded only in the bridge's private worker.
// Compare CLR references directly, keeping them within the process. No hashes.
using System;
using System.Collections.Generic;
using System.Management.Automation;
using System.Management.Automation.Host;
using System.Reflection;

public static class ProbeFrameIdentity
{
    private static object firstHost, localFrame, localRunspace, pinnedFrame, pinnedRunspace;
    private static object previousFrame, previousRunspace;
    private static PropertyInfo Property(Type type, string name)
    {
        const BindingFlags flags = BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
        for (var t = type; t != null; t = t.BaseType)
        {
            var property = t.GetProperty(name, flags | BindingFlags.DeclaredOnly);
            if (property != null) return property;
        }
        foreach (var it in type.GetInterfaces())
        {
            var property = it.GetProperty(name, flags);
            if (property != null) return property;
        }
        return null;
    }

    public static Dictionary<string, bool> Sample(IHostSupportsInteractiveSession host)
    {
        var property = Property(host.GetType(), "CurrentRunspace");
        var frame = property?.GetValue(host);
        var runspace = host.Runspace;
        var wrapped = frame == null ? null : Property(frame.GetType(), "Runspace")?.GetValue(frame);
        if (firstHost == null && !host.IsRunspacePushed)
        {
            firstHost = host;
            localFrame = frame;
            localRunspace = runspace;
        }
        if (pinnedRunspace == null && host.IsRunspacePushed)
        {
            pinnedFrame = frame;
            pinnedRunspace = runspace;
        }
        var result = new Dictionary<string, bool> {
            ["present"] = frame != null,
            ["referenceType"] = frame != null && !frame.GetType().IsValueType,
            ["stableRead"] = frame != null && ReferenceEquals(frame, property.GetValue(host)),
            ["linked"] = runspace != null && ReferenceEquals(wrapped, runspace),
            ["sameHost"] = ReferenceEquals(firstHost, host),
            ["localFrame"] = frame != null && ReferenceEquals(localFrame, frame),
            ["localRunspace"] = runspace != null && ReferenceEquals(localRunspace, runspace),
            ["pinnedFrame"] = frame != null && ReferenceEquals(pinnedFrame, frame),
            ["pinnedRunspace"] = runspace != null && ReferenceEquals(pinnedRunspace, runspace),
            ["previousFrame"] = frame != null && ReferenceEquals(previousFrame, frame),
            ["previousRunspace"] = runspace != null && ReferenceEquals(previousRunspace, runspace)
        };
        previousFrame = frame;
        previousRunspace = runspace;
        return result;
    }
}
