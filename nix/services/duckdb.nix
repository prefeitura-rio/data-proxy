{ pkgs, sources }:
pkgs.linkFarm "plugin-config" [
  {
    name = "data-proxy.json";
    path = pkgs.writeText "data-proxy.json" (
      builtins.toJSON {
        pg_data_proxy_duckdb = {
          maxMemory = "1GB";
          threads = 4;
          inherit sources;
          secrets.storage = {
            size = "1Gi";
            storageClass = "";
            accessMode = "ReadWriteMany";
          };
          ducklake = {
            catalogPath = "ducklake";
            targetFileSize = "512MB";
            snapshotExpiration = "7d";
            maxSnapshots = 5;
            maxCompactedFiles = 10;
            rewriteDeleteThreshold = 0.95;
            readerSecret = "";
          };
        };
      }
    );
  }
  {
    name = "sync.json";
    path = pkgs.writeText "sync.json" (
      builtins.toJSON {
        duckdb = {
          memoryLimit = "1GB";
          threads = 2;
          tempDirectory = "/tmp/duckdb";
          tempVolume = {
            enabled = false;
            type = "ephemeral";
            size = "50Gi";
            storageClassName = "";
          };
          sources = [ ];
        };
      }
    );
  }
]
