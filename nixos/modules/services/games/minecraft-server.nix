{
  config,
  lib,
  pkgs,
  ...
}:
let
  inherit (lib)
    mapAttrs'
    nameValuePair
    ;

  cfg = config.services.minecraft-server;

  # We don't allow eula=false anyways
  eulaFile = builtins.toFile "eula.txt" ''
    # eula.txt managed by NixOS Configuration
    eula=true
  '';

  cfgToString = v: if builtins.isBool v then lib.boolToString v else toString v;

  stopScript = pkgs.writeShellScript "minecraft-server-stop" ''
    echo stop > "$1"

    # Wait for the PID of the minecraft server to disappear before
    # returning, so systemd doesn't attempt to SIGKILL it.
    while kill -0 "$2" 2> /dev/null; do
      sleep 1s
    done
  '';

  # To be able to open the firewall, we need to read out port values in the
  # server properties, but fall back to the defaults when those don't exist.
  # These defaults are from https://minecraft.wiki/w/Server.properties#Java_Edition
  defaultServerPort = 25565;

  serverSubmodule = lib.types.submodule {
    options = {
      declarative = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to use a declarative Minecraft server configuration.
          Only if set to `true`, the options
          {option}`services.minecraft-server.whitelist` and
          {option}`services.minecraft-server.serverProperties` will be
          applied.
        '';
      };

      openFirewall = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether to open ports in the firewall for the server.
        '';
      };

      whitelist = lib.mkOption {
        type =
          let
            minecraftUUID =
              lib.types.strMatching "[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"
              // {
                description = "Minecraft UUID";
              };
          in
          lib.types.attrsOf minecraftUUID;
        default = { };
        description = ''
          Whitelisted players, only has an effect when
          {option}`services.minecraft-server.declarative` is
          `true` and the whitelist is enabled
          via {option}`services.minecraft-server.serverProperties` by
          setting `white-list` to `true`.
          This is a mapping from Minecraft usernames to UUIDs.
          You can use <https://mcuuid.net/> to get a
          Minecraft UUID for a username.
        '';
        example = lib.literalExpression ''
          {
            username1 = "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx";
            username2 = "yyyyyyyy-yyyy-yyyy-yyyy-yyyyyyyyyyyy";
          };
        '';
      };

      serverProperties = lib.mkOption {
        type =
          with lib.types;
          attrsOf (oneOf [
            bool
            int
            str
          ]);
        default = { };
        example = lib.literalExpression ''
          {
            server-port = 43000;
            difficulty = 3;
            gamemode = 1;
            max-players = 5;
            motd = "NixOS Minecraft server!";
            white-list = true;
            enable-rcon = true;
            "rcon.password" = "hunter2";
          }
        '';
        description = ''
          Minecraft server properties for the server.properties file. Only has
          an effect when {option}`services.minecraft-server.declarative`
          is set to `true`. See
          <https://minecraft.wiki/w/Server.properties#Java_Edition>
          for documentation on these values.
        '';
      };

      package = lib.mkPackageOption pkgs "minecraft-server" {
        example = "pkgs.minecraft-server_1_12_2";
      };

      jvmOpts = lib.mkOption {
        type = lib.types.separatedString " ";
        default = "-Xmx2048M -Xms2048M";
        # Example options from https://minecraft.wiki/w/Tutorial:Server_startup_script
        example =
          "-Xms4092M -Xmx4092M -XX:+UseG1GC -XX:+CMSIncrementalPacing "
          + "-XX:+CMSClassUnloadingEnabled -XX:ParallelGCThreads=2 "
          + "-XX:MinHeapFreeRatio=5 -XX:MaxHeapFreeRatio=10";
        description = "JVM options for the Minecraft server.";
      };
    };
  };

  createService = instance: {
    description = "Minecraft Server Service for ${instance.name}";
    wantedBy = [ "multi-user.target" ];
    requires = [ "minecraft-server-${instance.name}.socket" ];
    after = [
      "network.target"
      "minecraft-server-${instance.name}.socket"
    ];

    serviceConfig = {
      ExecStart = "${instance.package}/bin/minecraft-server ${instance.jvmOpts}";
      ExecStop = "${stopScript} ${instance.stdin} $MAINPID";
      Restart = "always";
      User = "minecraft";
      WorkingDirectory = if (singleServer) then cfg.dataDir else "${cfg.dataDir}/${instance.name}";

      StandardInput = "socket";
      StandardOutput = "journal";
      StandardError = "journal";

      # Hardening
      CapabilityBoundingSet = [ "" ];
      DeviceAllow = [ "" ];
      LockPersonality = true;
      PrivateDevices = true;
      PrivateTmp = true;
      PrivateUsers = true;
      ProtectClock = true;
      ProtectControlGroups = true;
      ProtectHome = true;
      ProtectHostname = true;
      ProtectKernelLogs = true;
      ProtectKernelModules = true;
      ProtectKernelTunables = true;
      ProtectProc = "invisible";
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
      RestrictNamespaces = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      SystemCallArchitectures = "native";
      UMask = "0077";
    };

    preStart = ''
      ln -sf ${eulaFile} eula.txt
    ''
    + (
      if instance.declarative then
        ''

          if [ -e .declarative ]; then

            # Was declarative before, no need to back up anything
            ln -sf ${instance.whitelistFile} whitelist.json
            cp -f ${instance.serverPropertiesFile} server.properties

          else

            # Declarative for the first time, backup stateful files
            ln -sb --suffix=.stateful ${instance.whitelistFile} whitelist.json
            cp -b --suffix=.stateful ${instance.serverPropertiesFile} server.properties

            # server.properties must have write permissions, because every time
            # the server starts it first parses the file and then regenerates it..
            chmod +w server.properties
            echo "Autogenerated file that signifies that this server configuration is managed declaratively by NixOS" \
              > .declarative

          fi
        ''
      else
        ''
          if [ -e .declarative ]; then
            rm .declarative
          fi
        ''
    );
  };
  createSocket = instance: {
    bindsTo = [ "minecraft-server-${instance.name}.service" ];
    socketConfig = {
      ListenFIFO = instance.stdin;
      SocketMode = "0660";
      SocketUser = "minecraft";
      SocketGroup = "minecraft";
      RemoveOnStop = true;
      FlushPending = true;
    };
  };

  sockets = builtins.mapAttrs (_name: instance: createSocket instance) instances;
  services = builtins.mapAttrs (_name: instance: createService instance) instances;

  instances = mapAttrs' (
    name: instance:
    nameValuePair ("minecraft-server-${name}") (
      instance
      // {
        inherit name;

        serverPort = instance.serverProperties.server-port or defaultServerPort;

        rconPort =
          if instance.serverProperties.enable-rcon or false then
            instance.serverProperties."rcon.port" or 25575
          else
            null;

        queryPort =
          if instance.serverProperties.enable-query or false then
            instance.serverProperties."query.port" or 25565
          else
            null;

        whitelistFile = pkgs.writeText "minecraft-server-${instance.name}-whitelist.json" (
          builtins.toJSON (
            lib.mapAttrsToList (n: v: {
              name = n;
              uuid = v;
            }) instance.whitelist
          )
        );

        serverPropertiesFile = pkgs.writeText "minecraft-server-${instance.name}-server.properties" (
          ''
            # server.properties managed by NixOS configuration
          ''
          + lib.concatStringsSep "\n" (
            lib.mapAttrsToList (n: v: "${n}=${cfgToString v}") instance.serverProperties
          )
        );

        stdin = if (singleServer) then "/run/minecraft-server.stdin" else "/run/minecraft-server/${instance.name}.stdin";
      }
    )
  ) cfg.instances;

  serverPorts = builtins.foldl' (
    ports: instance: ports ++ lib.optional instance.openFirewall instance.serverPort
  ) [ ] (builtins.attrValues instances);
  queryPorts = builtins.foldl' (
    acc: instance:
    acc
    ++ lib.optional (
      instance.openFirewall && instance.declarative && instance.queryPort != null
    ) instance.queryPort
  ) [ ] (builtins.attrValues instances);
  rconPorts = builtins.foldl' (
    acc: instance:
    acc
    ++ lib.optional (
      instance.openFirewall && instance.declarative && instance.rconPort != null
    ) instance.rconPort
  ) [ ] (builtins.attrValues instances);
  allPorts = serverPorts ++ queryPorts ++ rconPorts;

  singleServer = 1 == builtins.length (builtins.attrNames cfg.instances);
in
{
  options = {
    services.minecraft-server = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          If enabled, start a Minecraft Server. The server
          data will be loaded from and saved to
          {option}`services.minecraft-server.dataDir`.
        '';
      };

      eula = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Whether you agree to [Mojangs EULA](https://www.minecraft.net/eula).
          This option must be set to `true` to run Minecraft server.
        '';
      };

      dataDir = lib.mkOption {
        type = lib.types.path;
        default = "/var/lib/minecraft";
        description = ''
          Directory to store Minecraft database and other state/data files.

          In single-server mode, the server data is stored directly in this directory.

          In multi-server mode, this directory is used as a base directory containing
          one subdirectory per server instance, named after the attribute key of each
          server configuration.

          Each instance will store its state in:
          /var/lib/minecraft/<instance-name>/
        '';
      };

      instances = lib.mkOption {
        type = lib.types.attrsOf serverSubmodule;
        default = {};
        description = ''
          Minecraft server instances to run.

          Each instance will store its state in a subdirectory of
          {option}`services.minecraft-server.dataDir` named after the instance key,
          except when only a single instance named `minecraft-server` is configured,
          in which case state is stored directly in
          {option}`services.minecraft-server.dataDir`
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.minecraft = {
      description = "Minecraft server service user";
      home = cfg.dataDir;
      createHome = true;
      isSystemUser = true;
      group = "minecraft";
    };
    users.groups.minecraft = { };

    systemd.sockets = sockets;

    systemd.services = services;

    networking.firewall = {
      allowedUDPPorts = serverPorts;
      allowedTCPPorts = serverPorts ++ queryPorts ++ rconPorts;
    };

    assertions = [
      {
        assertion = cfg.eula;
        message =
          "You must agree to Mojangs EULA to run minecraft-server."
          + " Read https://account.mojang.com/documents/minecraft_eula and"
          + " set `services.minecraft-server.eula` to `true` if you agree.";
      }
      {
        assertion = builtins.length (builtins.attrNames cfg.instances) >= 1;
        message = "services.minecraft-server.instances must have at least one server configured.";
      }
      {
        assertion = builtins.length allPorts == builtins.length lib.lists.unique allPorts;
        message = ''
          Duplicate ports detected.
          Two servers cannot listen on the same ports, including query and rcon ports.
          Sorted list of ports:
          ${lib.concatMapStringsSep "\n" toString (lib.sort (a: b: a < b) allPorts)}
        '';
      }
    ];

  };

  imports = [
    (lib.mkRenamedOptionModule
      [ "services" "minecraft-server" "declarative" ]
      [ "services" "minecraft-server" "instances" "minecraft-server" "declarative" ])
    (lib.mkRenamedOptionModule
      [ "services" "minecraft-server" "openFirewall" ]
      [ "services" "minecraft-server" "instances" "minecraft-server" "openFirewall" ])
    (lib.mkRenamedOptionModule
      [ "services" "minecraft-server" "whitelist" ]
      [ "services" "minecraft-server" "instances" "minecraft-server" "whitelist" ])
    (lib.mkRenamedOptionModule
      [ "services" "minecraft-server" "serverProperties" ]
      [ "services" "minecraft-server" "instances" "minecraft-server" "serverProperties" ])
    (lib.mkRenamedOptionModule
      [ "services" "minecraft-server" "package" ]
      [ "services" "minecraft-server" "instances" "minecraft-server" "package" ])
    (lib.mkRenamedOptionModule
      [ "services" "minecraft-server" "jvmOpts" ]
      [ "services" "minecraft-server" "instances" "minecraft-server" "jvmOpts" ])
  ];
}
