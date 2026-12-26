#nullable enable
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading;
using System.Xml;
using System.Xml.Linq;

namespace NuGetParser
{
    public class Restorer
    {
        // NuGet retries single requests, but not every read of a response body: one stalled feed response
        // can fail the whole restore. The packages folder and http cache are kept, so a retry is cheap.
        private static readonly int[] RetryDelaysSeconds = {15, 45, 90};

        // The feeds answered, but a listed package cannot be resolved or is incompatible. Retrying does not help.
        // Existing package lists contain unused entries like this, so they are reported without failing the fetch.
        private static readonly Regex UnresolvedPackage = new Regex(@"\berror (NU110\d|NU12\d\d|NU1605)\b");

        private static readonly Regex RejectedCredentials = new Regex(
            @"Response status code does not indicate success: 40[13]\b");

        private static readonly Regex ErrorLine = new Regex(@"\berror( [A-Z]+\d+)? ?:");

        private readonly NuGetContext _context;
        private readonly string _specPath;
        private readonly string _dotnetPath;
        private readonly string _testLogger;
        private readonly string _dir;

        public Restorer(NuGetContext context)
        {
            _context = context;
            _specPath = context.Args["spec_path"];
            _dotnetPath = context.Args["dotnet_path"];
            _testLogger = context.Args["test_logger"];
            
            _dir = Path.GetDirectoryName(_specPath)!;
        }

        public void Restore()
        {
            var (fetchProject, frameworks) = MakeRestoreProjects();
            for (var attempt = 1;; attempt++)
            {
                var (exitCode, errors) = RunRestore(fetchProject);
                if (exitCode == 0) break;

                // Any other error, such as a feed that did not answer, may hide more packages: do not accept it.
                if (errors.Count > 0 && errors.All(UnresolvedPackage.IsMatch))
                {
                    // One line per error: nuget.bzl shows the lines with this prefix to the user.
                    foreach (var error in errors)
                        Console.WriteLine($"WARNING: listed NuGet package not restored: {error}");
                    break;
                }

                var rejected = errors.Any(RejectedCredentials.IsMatch);
                if (rejected || attempt > RetryDelaysSeconds.Length)
                {
                    throw new CustomException(
                        $"NuGet restore failed with exit code {exitCode} after {attempt} attempt(s)" +
                        (rejected ? ", not retrying rejected credentials" : "") + ":\n" +
                        string.Join("\n", errors));
                }

                var delay = RetryDelaysSeconds[attempt - 1];
                Console.WriteLine($"NuGet restore attempt {attempt} failed, retrying in {delay}s");
                Thread.Sleep(TimeSpan.FromSeconds(delay));
            }

            _context.Frameworks = frameworks.Values.ToList();
        }

        private (int exitCode, List<string> errors) RunRestore(string fetchProject)
        {
            var startInfo = new ProcessStartInfo(_dotnetPath, $"restore {fetchProject}")
            {
                WorkingDirectory = _dir,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            // A lingering MSBuild node would hold the redirected pipes open and block WaitForExit.
            startInfo.Environment["MSBUILDDISABLENODEREUSE"] = "1";

            var errors = new List<string>();
            using var dotnet = new Process {StartInfo = startInfo};
            DataReceivedEventHandler onLine = (_, e) =>
            {
                if (e.Data == null) return;
                lock (errors)
                {
                    Console.WriteLine(e.Data);
                    var line = e.Data.Trim();
                    if (ErrorLine.IsMatch(line) && !errors.Contains(line)) errors.Add(line);
                }
            };
            dotnet.OutputDataReceived += onLine;
            dotnet.ErrorDataReceived += onLine;
            dotnet.Start();
            dotnet.BeginOutputReadLine();
            dotnet.BeginErrorReadLine();
            dotnet.WaitForExit();
            return (dotnet.ExitCode, errors);
        }

        private (string fetchPath, Dictionary<string, FrameworkInfo> frameworks) MakeRestoreProjects()
        {
            var specList = File.ReadAllLines(_specPath);
            var frameworks = ParsePackageGroups(specList);
            var dir = Path.GetDirectoryName(_specPath)!;
            var projects = new List<string>();
            foreach (var framework in frameworks.Values)
            {
                for (int i = 0; i < framework.RestoreGroups.Count; i++)
                {
                    var group = framework.RestoreGroups[i];
                    var builder = new ProjectBuilder("Microsoft.NET.Sdk");
                    builder.SetTfm(framework.Tfm);
                    builder.AddPackages(group.Packages.Select(p => (p.Key, p.Value)));

                    var projectFileName = $"{framework.Tfm}.{i + 1}.proj";
                    projects.Add(projectFileName);
                    var path = Path.Combine(dir!, projectFileName);

                    group.ProjectFileName = projectFileName;
                    group.ObjDirectory = Path.Combine(dir, "_obj", Path.GetFileNameWithoutExtension(projectFileName));
                    builder.Save(path);
                }
            }

            var fetchBuilder = new ProjectBuilder("Microsoft.Build.Traversal/3.0.3");
            fetchBuilder.AddReferences(projects);
            var fetchPath = Path.Combine(dir!, "nuget.fetch.proj");
            fetchBuilder.Save(fetchPath);

            var targets = new XElement("Project",
                new XElement("ItemGroup",
                    new XElement("PackageReference",
                        new XAttribute("Update", "RulesMSBuild.Runfiles"),
                        new XAttribute("Version", Environment.GetEnvironmentVariable("RULES_MSBUILD_VERSION")!)
                    )
                )
            );
            using var textWriter = File.CreateText(Path.Combine(dir, "Directory.Build.targets"));
            using var writer = XmlWriter.Create(textWriter, new XmlWriterSettings() {Indent = true});
            targets.Save(writer);
            
            return (fetchPath, frameworks);
        }

        private Dictionary<string, FrameworkInfo> ParsePackageGroups(string[] specList)
        {
            var frameworks = new Dictionary<string, FrameworkInfo>(StringComparer.OrdinalIgnoreCase);
            var loggerParts = _testLogger.Split("/");
            var loggerName = loggerParts[0];
            var loggerVersion = loggerParts[1];
            foreach (var spec in specList)
            {
                var parts = spec.Split(":");
                string? packageName = null;
                string packageVersion = null!;
                if (parts.Length > 1)
                {
                    var packageParts = parts[0].Split("/");
                    packageName = packageParts[0];
                    packageVersion = packageParts[1];
                }

                var tfms = parts.Last().Split(",");
                foreach (var tfm in tfms)
                {
                    if (string.IsNullOrEmpty(tfm))
                        throw new CustomException($"Invalid tfm '{tfm}'");

                    if (!frameworks.TryGetValue(tfm, out var tfmInfo))
                    {
                        tfmInfo = new FrameworkInfo(tfm);
                        frameworks[tfm] = tfmInfo;
                        tfmInfo.AddPackage(loggerName, loggerVersion);
                    }

                    if (packageName == null) continue;

                    tfmInfo.AddPackage(packageName, packageVersion);
                }
            }

            return frameworks;
        }
    }
}