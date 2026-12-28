namespace PowerShellToolsPro.Packager.ConsoleHost
{
    using System;
    using System.Collections.Generic;
    using System.IO;
    using System.IO.Compression;

    // This source is embedded in each generated host. Cleanup stays in the instance
    // that created the files. Never accept a cleanup target from the command line.
    internal sealed class ModuleDirectory : IDisposable
    {
        private readonly List<string> directories = new List<string>();
        private readonly List<string> files = new List<string>();
        private bool disposed;

        public string Location { get; private set; }

        public void Extract(string resourceName)
        {
            using (var stream = typeof(ModuleDirectory).Assembly.GetManifestResourceStream(resourceName))
            {
                if (stream == null) return;

                Extract(stream, Path.GetTempPath());
            }
        }

        internal void Extract(Stream stream, string parent)
        {
            using (var archive = new ZipArchive(stream, ZipArchiveMode.Read, true))
            {
                Location = Path.GetFullPath(Path.Combine(parent, Guid.NewGuid().ToString("N")));
                CreateDirectory(Location);
                foreach (var entry in archive.Entries)
                {
                    ExtractEntry(entry);
                }
            }
        }

        internal void MoveTo(string destination)
        {
            Directory.Move(Location, destination);
            disposed = true;
        }

        private void ExtractEntry(ZipArchiveEntry entry)
        {
            var parts = entry.FullName.Replace('\\', '/').Split('/');
            var directory = Location;
            for (var i = 0; i < parts.Length; i++)
            {
                var part = parts[i];
                if (part.Length == 0 && i == parts.Length - 1) return;
                if (part.Length == 0 || part == "." || part == ".." || part.IndexOf(':') >= 0 ||
                    (Path.DirectorySeparatorChar == '\\' && (part.EndsWith(".") || part.EndsWith(" "))))
                {
                    throw new InvalidDataException("Invalid module archive path.");
                }

                var path = Path.Combine(directory, part);
                if (i < parts.Length - 1)
                {
                    CreateDirectory(path);
                    directory = path;
                    continue;
                }

                using (var input = entry.Open())
                using (var output = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    files.Add(path);
                    input.CopyTo(output);
                }
            }
        }

        private void CreateDirectory(string path)
        {
            if (!Directory.Exists(path))
            {
                Directory.CreateDirectory(path);
                directories.Add(path);
            }

            if (!directories.Contains(path) || (File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0)
            {
                throw new IOException("Unexpected module directory.");
            }
        }

        public void Dispose()
        {
            if (disposed) return;
            disposed = true;
            foreach (var path in files) Remove(path, false);
            for (var i = directories.Count - 1; i >= 0; i--) Remove(directories[i], true);
        }

        private void Remove(string path, bool directory)
        {
            try
            {
                // Leave changed directory trees and locked modules alone.
                for (var current = path; ; current = Path.GetDirectoryName(current))
                {
                    if ((File.GetAttributes(current) & FileAttributes.ReparsePoint) != 0) return;
                    if (current == Location) break;
                }

                if (directory) Directory.Delete(path);
                else File.Delete(path);
            }
            catch (Exception ex) when (ex is IOException || ex is UnauthorizedAccessException)
            {
                System.Diagnostics.Trace.TraceWarning(ex.Message);
            }
        }
    }
}
