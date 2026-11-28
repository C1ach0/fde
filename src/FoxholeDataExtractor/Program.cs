using Newtonsoft.Json;

namespace FoxholeDataExtractor;

public static class Program
{
    public static int Main(string[] args)
    {
        try
        {
            var command = args.FirstOrDefault() ?? "help";
            var gameDir = Arg(args, "--game-dir") ?? Environment.GetEnvironmentVariable("FOXHOLE_GAME_DIR") ?? "/game";
            var output = Arg(args, "--output") ?? Environment.GetEnvironmentVariable("OUTPUT_DIR") ?? "./output";
            var modsDir = Arg(args, "--mods-dir") ?? Environment.GetEnvironmentVariable("MODS_DIR") ?? "/mods";

            if (command == "info")
            {
                Console.WriteLine($"Game: {Path.GetFullPath(gameDir)}");
                Console.WriteLine($"Output: {Path.GetFullPath(output)}");
                Console.WriteLine($"PAKs: {GameProvider.ResolvePakDirectory(gameDir)}");
                return 0;
            }

            if (command == "version")
            {
                // Prints "<version> <update-dir>", e.g. "1.67.10.2 update-67". Used by entrypoint.sh
                // to pick output/update-XX/. Exits 1 when the version cannot be read.
                var detected = GameVersion.Detect(gameDir);
                if (detected == null) { Console.Error.WriteLine("Game version not found."); return 1; }
                Console.WriteLine($"{detected.Version} {detected.UpdateDirectory}");
                return 0;
            }

            if (command == "diff")
                return RunDiff(args, output);

            if (command != "extract")
            {
                Console.WriteLine("Usage: extract [--game-dir PATH] [--output PATH] [--config FILE] [--build-id ID] [--branch NAME] [--mods-dir PATH] [--no-mods]");
                Console.WriteLine("       diff --old FILE --new FILE [--output PATH]");
                Console.WriteLine("       info [--game-dir PATH] [--output PATH]");
                Console.WriteLine("       version [--game-dir PATH]");
                return command == "help" ? 0 : 2;
            }

            var configPath = Arg(args, "--config") ?? "./config/extraction.json";
            var config = JsonConvert.DeserializeObject<ExtractionConfig>(File.ReadAllText(configPath))
                         ?? throw new InvalidOperationException("Invalid extraction config");
            var gameVersion = GameVersion.Detect(gameDir);
            Console.WriteLine(gameVersion == null ? "Game version: unknown" : $"Game version: {gameVersion.Version} (Update {gameVersion.Update})");
            var provider = GameProvider.Create(gameDir);
            var result = new Extractor(provider, null, config, Path.GetFullPath(output), Path.GetFullPath(gameDir), isMod: false)
                .Run(Arg(args, "--build-id"), gameVersion, Arg(args, "--branch") ?? "public");

            // Mods are intentionally independent datasets. A mod can override the same object
            // path as another mod, so merging all PAKs in one provider would lose provenance.
            // --no-mods: beta branches (devbranch). Mod PAKs (e.g. clean icons) target the live game
            // and are not up to date for the next update, so they are not extracted there.
            var modsEnabled = config.Mods.Enabled && !args.Contains("--no-mods");
            var mods = modsEnabled ? GameProvider.CreateMods(modsDir) : new List<GameProvider.MountedMod>();
            try
            {
                foreach (var mod in mods)
                {
                    var modOutput = Path.Combine(Path.GetFullPath(output), "mods", SafeDirectoryName(mod.Name));
                    Console.WriteLine($"Extracting mod '{mod.Name}' -> {modOutput}");
                    var modConfig = CreateModConfig(config);
                    new Extractor(mod.Provider, null, modConfig, modOutput, mod.Name, isMod: true)
                        .Run(Arg(args, "--build-id"), gameVersion, Arg(args, "--branch") ?? "public");
                }
            }
            finally { foreach (var mod in mods) mod.Dispose(); }

            Console.WriteLine($"Done: {result.Items.Count} catalogue entries; {mods.Count} mods extracted separately.");
            return 0;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine(ex);
            return 1;
        }
    }

    private static int RunDiff(string[] args, string output)
    {
        var oldPath = Arg(args, "--old") ?? throw new ArgumentException("--old is required");
        var newPath = Arg(args, "--new") ?? throw new ArgumentException("--new is required");
        var oldItems = JsonConvert.DeserializeObject<List<Newtonsoft.Json.Linq.JObject>>(File.ReadAllText(oldPath)) ?? new();
        var newItems = JsonConvert.DeserializeObject<List<Newtonsoft.Json.Linq.JObject>>(File.ReadAllText(newPath)) ?? new();

        var oldMap = oldItems.Where(x => x["CodeName"] != null).ToDictionary(x => x["CodeName"]!.ToString(), StringComparer.Ordinal);
        var newMap = newItems.Where(x => x["CodeName"] != null).ToDictionary(x => x["CodeName"]!.ToString(), StringComparer.Ordinal);
        var added = newMap.Keys.Except(oldMap.Keys).Order().ToArray();
        var removed = oldMap.Keys.Except(newMap.Keys).Order().ToArray();
        var modified = newMap.Keys.Intersect(oldMap.Keys)
            .Where(k => !Equals(newMap[k], oldMap[k])).Order().ToArray();

        var result = new { generatedAt = DateTimeOffset.UtcNow, added, modified, removed };
        var path = Path.Combine(output, "changes.json");
        Extractor.WriteJson(path, result);
        Console.WriteLine($"Added {added.Length}, modified {modified.Length}, removed {removed.Length}");
        return 0;
    }

    private static ExtractionConfig CreateModConfig(ExtractionConfig source) => new()
    {
        Catalog = new CatalogConfig { IncludePrefixes = source.Catalog.IncludePrefixes.ToArray() },
        Raw = new RawConfig { Enabled = source.Mods.WriteRawJson },
        Assets = new AssetsConfig { Icons = source.Assets.Icons, Maps = source.Assets.Maps, Audio = source.Assets.Audio, Meshes = source.Assets.Meshes },
        Maps = new MapsConfig { Enabled = false, CalculateRegions = false, UseWarApiRegions = false, WarApiBaseUrl = source.Maps.WarApiBaseUrl },
        Mods = new ModsConfig { Enabled = false, WriteRawJson = false }
    };

    private static string SafeDirectoryName(string value)
    {
        foreach (var c in Path.GetInvalidFileNameChars()) value = value.Replace(c, '_');
        return value;
    }

    private static string? Arg(string[] args, string name)
    {
        var i = Array.IndexOf(args, name);
        return i >= 0 && i + 1 < args.Length ? args[i + 1] : null;
    }
}
