using System;
using PowerShellToolsPro.Packager;
using PowerShellToolsPro.Packager.Config;
using Xunit;

namespace PowerShellToolsPro.Test.Packager
{
    public class ValidateStageTests
    {
        [Theory]
        [InlineData("net11.0")]
        [InlineData("net11.0-windows")]
        public void ShouldAcceptPowerShell77TargetsWithoutWarnings(string framework)
        {
            var process = new PackageProcess();
            process.Config.Package.DotNetVersion = framework;
            process.Config.Package.PowerShellVersion = "7.7.1";

            var stage = new ValidateStage();
            var warnings = new System.Collections.Generic.List<string>();
            stage.OnWarningMessage += (sender, message) => warnings.Add(message);

            Assert.True(stage.Execute(process, null).Success);
            Assert.Empty(warnings);
        }

        [Fact]
        public void ShouldRejectDotNetFrameworkWithPowerShellCore()
        {
            var process = new PackageProcess
            {
                Config = new PsPackConfig
                {
                    Package = new PackageConfig
                    {
                        DotNetVersion = "v4.6.2",
                        PowerShellVersion = "7.4.1"
                    }
                }
            };

            var ex = Assert.Throws<Exception>(() => new ValidateStage().Execute(process, null));

            Assert.Contains(".NET Framework target 'v4.6.2' is not supported with PowerShell '7.4.1'", ex.Message);
        }
    }
}
