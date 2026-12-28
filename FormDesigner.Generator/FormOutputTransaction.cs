using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Security.Cryptography;

namespace IMS.FormDesigner
{
    // All companions are siblings. Keep staging on the same volume so each move or
    // replacement can fail without truncating a destination.
    public sealed class FormOutputTransaction : IDisposable
    {
        private readonly string directory;
        private readonly string[] files;
        private readonly Dictionary<string, string> originals;
        private bool recoveryRequired;
        private bool committed;

        public FormOutputTransaction(params string[] outputs)
        {
            files = outputs.Select(Path.GetFullPath).ToArray();
            var parent = Path.GetDirectoryName(files[0]);
            if (files.Any(file => !string.Equals(Path.GetDirectoryName(file), parent, StringComparison.OrdinalIgnoreCase)) ||
                files.Distinct(StringComparer.OrdinalIgnoreCase).Count() != files.Length)
            {
                throw new ArgumentException("Form outputs must be distinct files in the same directory.");
            }

            originals = files.ToDictionary(file => file, Fingerprint, StringComparer.OrdinalIgnoreCase);
            directory = Path.Combine(parent, ".form-" + Guid.NewGuid().ToString("N"));
            if (Directory.Exists(directory)) throw new IOException("Form staging directory already exists.");
            Directory.CreateDirectory(directory);
        }

        // On Windows exclusive handles also detect hard-link aliases without opening
        // the original script for writing.
        public static void CheckDistinctFiles(string input, string[] outputs)
        {
            var handles = new List<FileStream>();
            try
            {
                handles.Add(File.OpenRead(input));
                foreach (var output in outputs.Where(File.Exists))
                    handles.Add(File.Open(output, FileMode.Open, FileAccess.Read, FileShare.None));
            }
            finally
            {
                foreach (var handle in handles) handle.Dispose();
            }
        }

        public string Stage(string file)
        {
            file = Path.GetFullPath(file);
            if (!originals.ContainsKey(file)) throw new ArgumentException("Unknown form output.", nameof(file));
            return Path.Combine(directory, Path.GetFileName(file));
        }

        private static string Fingerprint(string file)
        {
            try
            {
                var attributes = File.GetAttributes(file);
                if ((attributes & (FileAttributes.Directory | FileAttributes.ReparsePoint | FileAttributes.ReadOnly)) != 0)
                {
                    throw new IOException("Cannot replace form output: " + file);
                }
                using (var stream = File.OpenRead(file))
                using (var hash = SHA256.Create())
                {
                    return Convert.ToBase64String(hash.ComputeHash(stream));
                }
            }
            catch (FileNotFoundException)
            {
                return null;
            }
        }

        public void Commit()
        {
            if (committed || recoveryRequired) throw new InvalidOperationException("Form transaction is complete.");
            var generated = files.ToDictionary(file => file, file => Fingerprint(Stage(file)));
            if (generated.Values.Any(value => value == null)) throw new IOException("Missing staged form output.");
            var published = new Stack<string>();
            try
            {
                foreach (var file in files)
                {
                    if (Fingerprint(file) != originals[file])
                        throw new IOException("Form output changed during generation: " + file);
                    if (generated[file] == originals[file]) continue;

                    if (originals[file] == null)
                        File.Move(Stage(file), file);
                    else
                        File.Replace(Stage(file), file, Stage(file) + ".previous");
                    published.Push(file);
                }
                committed = true;
            }
            catch (Exception failure)
            {
                foreach (var file in published)
                {
                    try
                    {
                        if (Fingerprint(file) != generated[file])
                            throw new IOException("Another writer changed " + file);
                        if (originals[file] == null)
                            File.Delete(file);
                        else
                            File.Replace(Stage(file) + ".previous", file, null);
                    }
                    catch (IOException) { recoveryRequired = true; }
                    catch (UnauthorizedAccessException) { recoveryRequired = true; }
                }
                if (recoveryRequired)
                    throw new IOException("Could not restore every form output. Recover previous files from " + directory, failure);
                throw;
            }
        }

        public void Dispose()
        {
            if (recoveryRequired) return;
            try
            {
                // Never recursively remove unknown files from an interrupted compiler.
                foreach (var file in files)
                {
                    File.Delete(Stage(file));
                    if (committed) File.Delete(Stage(file) + ".previous");
                }
                var bin = Path.Combine(directory, "bin");
                if (Directory.Exists(bin)) Directory.Delete(bin);
                Directory.Delete(directory);
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
        }
    }
}
