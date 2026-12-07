/* Points the Function App's database user at its current managed identity. Safe to re-run.
   Needed after the app is deleted and created again with the same name (setup-dev-vnet.ps1):
   the user keeps the old identity's SID, so the new identity cannot log in.
   Tokens:
     $(FUNC_APP)      the Function App, e.g. func-eds-dev
     $(FUNC_APP_SID)  SID of its managed identity (client ID as bytes)
   A recreated user has no permissions; setup-dev-vnet.ps1 copies them back from the holder
   user ($(FUNC_APP)-grants) afterwards. */

IF EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'$(FUNC_APP)' AND sid <> $(FUNC_APP_SID))
    DROP USER [$(FUNC_APP)];
GO

IF DATABASE_PRINCIPAL_ID(N'$(FUNC_APP)') IS NULL
    CREATE USER [$(FUNC_APP)] WITH SID = $(FUNC_APP_SID), TYPE = E;
GO

SELECT name, CONVERT(varchar(100), sid, 1) AS sid FROM sys.database_principals WHERE name = N'$(FUNC_APP)';
