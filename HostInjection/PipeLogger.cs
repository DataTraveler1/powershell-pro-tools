using System;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace PowerShellProTools.Common
{
    public class PipeLogger : IServerLogger, IDisposable
    {
        private readonly NamedPipeServerStream _pipe;

        public PipeLogger(string pipeName) : this(pipeName, CancellationToken.None) { }

        internal PipeLogger(string pipeName, CancellationToken lifetime)
        {
            _pipe = new NamedPipeServerStream(pipeName + "_log",
                lifetime.CanBeCanceled ? PipeDirection.InOut : PipeDirection.Out, 1,
                PipeTransmissionMode.Byte, PipeOptions.Asynchronous);
            try
            {
                using (var timeout = CancellationTokenSource.CreateLinkedTokenSource(lifetime))
                {
                    timeout.CancelAfter(30000);
                    _pipe.WaitForConnectionAsync(timeout.Token).GetAwaiter().GetResult();
                }
            }
            catch
            {
                Dispose();
                throw;
            }
        }

        // The opt-in client never writes to the logger. EOF means its owner is gone.
        internal async Task WatchDisconnect(CancellationToken lifetime, Action stop)
        {
            try { await _pipe.ReadAsync(new byte[1], 0, 1, lifetime).ConfigureAwait(false); }
            catch (OperationCanceledException) { }
            catch (ObjectDisposedException) { }
            catch (IOException) { }
            finally { stop(); }
        }

        public void WriteLog(string message)
        {
            var data = Encoding.UTF8.GetBytes(Convert.ToBase64String(Encoding.UTF8.GetBytes(message)));
            try
            {
                using (var timeout = new CancellationTokenSource(3000))
                {
                    _pipe.WriteAsync(data, 0, data.Length, timeout.Token).GetAwaiter().GetResult();
                }
            }
            catch (OperationCanceledException) { Dispose(); }
            catch (IOException) { Dispose(); }
            catch (ObjectDisposedException) { }
        }

        public void Dispose() => _pipe.Dispose();
    }
}
