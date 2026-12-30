using System;
using System.Reflection;
using Xunit;

namespace PowerShellToolsPro.Test
{
    public class EditorCommandDeadlineTests
    {
        private const long Now = 1_800_000_000_000L;

        // Bind directly to the signed host's internal method without exposing it to RPC.
        private static readonly Func<long, long, int> GetTimeout = typeof(PoshToolsServer)
            .GetMethod("GetEditorCommandTimeout", BindingFlags.NonPublic | BindingFlags.Static)
            .CreateDelegate<Func<long, long, int>>();

        [Theory]
        [InlineData(1, 1)]
        [InlineData(9999, 9999)]
        [InlineData(10000, 10000)]
        [InlineData(10001, 10000)]
        [InlineData(10002, 10000)]
        [InlineData(10049, 10000)]
        [InlineData(10050, 10000)]
        public void PreservesRemainingTimeAndCapsClockSkew(int remaining, int expected)
        {
            Assert.Equal(expected, GetTimeout(Now + remaining, Now));
        }

        [Theory]
        [InlineData(-1)]
        [InlineData(0)]
        [InlineData(10051)]
        [InlineData(12500)]
        public void RejectsExpiredOrExcessiveDeadlines(int remaining)
        {
            Assert.Throws<TimeoutException>(() => GetTimeout(Now + remaining, Now));
        }

        [Theory]
        [InlineData(long.MinValue, Now)]
        [InlineData(long.MaxValue, Now)]
        [InlineData(long.MaxValue, long.MinValue)]
        [InlineData(long.MinValue, long.MaxValue)] // Unchecked subtraction would yield one millisecond.
        public void RejectsExtremeTimestampsWithoutWrapping(long expires, long now)
        {
            Assert.Throws<TimeoutException>(() => GetTimeout(expires, now));
        }
    }
}
