/* History screen: the full image and the download link of one package.

   GET /api/history/{id}/image and GET /api/history/{id}/image/download-link (functions
   historyImage, historyImageDownload) read the row's image_url here. The first returns the
   blob as bytes; the second, a new short-lived download link. So the app never holds a
   storage URL.

   @history_id is the id the list returns: the package's first row. Later versions of
   the package (21_history_versions.sql) copy image_url from it, so its own image_url
   is the package's image.

   Safe to run again: CREATE OR ALTER and GRANT only. */

CREATE OR ALTER PROCEDURE dbo.sp_history_image_get
    @history_id BIGINT
AS
BEGIN
    SET NOCOUNT ON;
    SELECT image_url
    FROM   dbo.history
    WHERE  history_id = @history_id;
END;
GO

GRANT EXECUTE ON OBJECT::dbo.sp_history_image_get TO [$(FUNC_APP)];
GO

-- Check: one EXECUTE row for the Function App's user
SELECT pr.name AS grantee, pe.permission_name, OBJECT_NAME(pe.major_id) AS object_name
FROM   sys.database_permissions pe
JOIN   sys.database_principals pr ON pr.principal_id = pe.grantee_principal_id
WHERE  pe.major_id = OBJECT_ID(N'dbo.sp_history_image_get');
