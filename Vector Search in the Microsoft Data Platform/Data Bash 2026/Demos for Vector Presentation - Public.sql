USE StackOverflowMini;
GO

SELECT
	Id,
	AcceptedAnswerId,
	AnswerCount,
	Body
FROM dbo.Posts
WHERE Body LIKE '%SearchCriteria%'
OR Tags LIKE '%SearchCriteria%'
OR Title LIKE '%SearchCriteria%';

/*	TABLES:
		Posts: 1 row per Stack Overflow post (4.5GB)
		Comments: 1 row per Stack Overflow comment (250Mb)
		Votes: 1 row per vote on a post (97MB)
		Users: 1 row per Stack Overflow user (14MB)
		Badges: 1 row per user badge earned (14MB)
		LinkTypes: 1 row per link type lookup (<1KB)
		PostTypes: 1 row per post type lookup (<1KB)
*/
GO
-- Ensure all preview features, including those related to vector indexing are enabled.
ALTER DATABASE SCOPED CONFIGURATION SET PREVIEW_FEATURES = ON;
GO
-- Activate external rest API features
EXEC sys.sp_configure 'external rest endpoint enabled', 1;
RECONFIGURE;
GO
-- Create the master encryption key
CREATE MASTER KEY ENCRYPTION BY PASSWORD = 'StrongPasswordPlease!';
GO
-- Create a local database scoped credential for use in accessing Azure AI Foundry resources
CREATE DATABASE SCOPED CREDENTIAL [https://ed-testing-resource.openai.azure.com/]
	WITH IDENTITY = 'HTTPEndpointHeaders',
	SECRET = '{"api-key":"YourApiKeyFromAzureAiFoundryGoesHere"}';
GO

-- Create an external AI model for use in our semantic search demos
CREATE EXTERNAL MODEL OpenAI_Embedding
WITH (
  LOCATION   = 'https://ed-testing-resource.openai.azure.com/api/projects/Ed-Testing',
  API_FORMAT = 'Azure OpenAI',
  MODEL_TYPE = EMBEDDINGS,
  MODEL      = 'text-embedding-3-small',
  CREDENTIAL = [https://ed-testing-resource.openai.azure.com/]);
GO

/*	Add table to link posts to vector representation
*/
IF NOT EXISTS (SELECT * FROM sys.tables WHERE tables.name = 'PostsVectorLink')
BEGIN
	CREATE TABLE PostsVectorLink (
		PostsVectorLinkId INT NOT NULL IDENTITY(1,1)
			CONSTRAINT PK_PostsVectorLink PRIMARY KEY CLUSTERED,
		PostId INT NOT NULL CONSTRAINT FK_PostsVectorLink_Posts
			FOREIGN KEY REFERENCES dbo.Posts (Id),
		TitleVectorEmbedding VECTOR(1536) NULL,
		BodyVectorEmbedding VECTOR(1536) NULL,
		TagsVectorEmbedding VECTOR(1536) NULL);

	CREATE NONCLUSTERED INDEX IX_PostsVectorLink_PostId
		ON dbo.PostsVectorLink (PostId);
END
GO

/*	Add table to link comments to vector representation
*/
IF NOT EXISTS (SELECT * FROM sys.tables WHERE tables.name = 'CommentsVectorLink')
BEGIN
	CREATE TABLE CommentsVectorLink (
		CommentsVectorLinkId INT NOT NULL IDENTITY(1,1)
			CONSTRAINT PK_CommentsVectorLink PRIMARY KEY CLUSTERED,
		CommentId INT NOT NULL CONSTRAINT FK_CommentsVectorLink_Comments
			FOREIGN KEY REFERENCES dbo.Comments (Id),
		TextVectorEmbedding VECTOR(1536) NULL);

	CREATE NONCLUSTERED INDEX IX_CommentsVectorLink_CommentId
		ON dbo.CommentsVectorLink (CommentId);
END
GO
-- Estimate token usage needed to load this data:
-- This returns 1,565,425 posts and 275,658,700 estimated tokens.
SELECT COUNT(*) AS Posts,
       SUM(CAST(LEN(CONCAT(Title, N' ', Tags, N' ', Body)) AS bigint)) / 4 AS EstimatedTokens
FROM dbo.Posts;

-- This returns 1,373,756 comments and 50,913,112 estimated tokens.
SELECT COUNT(*) AS Comments,
       SUM(CAST(LEN([Text]) AS bigint)) / 4 AS EstTokens
FROM dbo.Comments;

/*	My token rate is 100000 per minute.
	Therefore, time to process posts is ~15.7mins
	Therefore, time to process comments is ~13.7mins
	Total time to process this data us 29.4mins
	Total token usage: 2,939,181
*/

-- Create table for rest endpoint responses, for error handling:
IF NOT EXISTS (SELECT * FROM sys.tables WHERE Tables.name = 'VectorEmbeddingResponse')
BEGIN
	CREATE TABLE dbo.VectorEmbeddingResponse (
		ErrorId INT IDENTITY(1,1)
			CONSTRAINT PK_VectorEmbeddingResponse PRIMARY KEY CLUSTERED,
		PostId INT NULL
			CONSTRAINT FK_VectorEmbeddingResponse_Posts FOREIGN KEY REFERENCES dbo.Posts (Id),
		CommentId INT NULL
			CONSTRAINT FK_VectorEmbeddingResponse_Comments FOREIGN KEY REFERENCES dbo.Comments (Id),
		ColumnName VARCHAR(100) NOT NULL,
		HttpCode INT NULL,
		Response NVARCHAR(MAX) NULL,
		ResponseTime DATETIME2 NOT NULL);

	CREATE NONCLUSTERED INDEX IX_VectorEmbeddingResponse_PostId
		ON VectorEmbeddingResponse (PostId);

	CREATE NONCLUSTERED INDEX IX_VectorEmbeddingResponse_CommentId
		ON VectorEmbeddingResponse (CommentId);
END
GO

/* Stored proc to handle requesting a vector embedding from Azure AI Foundry */
CREATE OR ALTER PROCEDURE dbo.GetEmbedding
	@Url VARCHAR(4000),
	@Credential SYSNAME,
	@Timeout SMALLINT,
	@Payload NVARCHAR(MAX),
	@Response NVARCHAR(MAX) OUTPUT,
	@MaxAttempts INT = 6
AS
BEGIN
	SET NOCOUNT ON;
	DECLARE @ResponseCode INT;
	DECLARE @Attempt INT = 0;
	DECLARE @Wait INT;
	DECLARE @Delay CHAR(8);

	WHILE 1 = 1
	BEGIN
		SELECT @Attempt = @Attempt + 1;
		SELECT @Response = NULL;

		BEGIN TRY
			EXEC @ResponseCode = sys.sp_invoke_external_rest_endpoint
				@url = @Url,
				@method = 'POST',
				@credential = @Credential,
				@payload = @Payload,
				@timeout = @Timeout,
				@response = @Response OUTPUT;
		END TRY
		BEGIN CATCH
			SELECT @ResponseCode = -1 * ERROR_NUMBER(); -- timeout / network error
			SELECT @Response = ERROR_MESSAGE();
			IF @Attempt >= 2 -- give exceptions one retry, then fail fast
			BEGIN
				RETURN @ResponseCode;
			END
		END CATCH;

		-- Done: success, a non-retryable error (e.g. 400), or out of attempts
		IF (@ResponseCode = 0) OR
		   (@ResponseCode > 0 AND @ResponseCode NOT IN (429, 500, 502, 503, 504)) OR
		   (@Attempt >= @MaxAttempts)
		BEGIN
			RETURN @ResponseCode;
		END

		-- Use Azure's retry-after header if present, otherwise back off 2, 4, 8, 16, 32 seconds
		SELECT @Wait = NULL;
		IF ISJSON(@Response) = 1
		BEGIN
			SELECT @Wait = COALESCE(
				TRY_CAST(JSON_VALUE(@Response, '$.response.headers."retry-after"') AS INT),
				TRY_CAST(JSON_VALUE(@Response, '$.response.headers."Retry-After"') AS INT));
		END
		SELECT @Wait = COALESCE(@Wait, POWER(2, @Attempt));

		IF @Wait < 1
		BEGIN
			SELECT @Wait = 1;
		END
		IF @Wait > 60
		BEGIN
			SELECT @Wait = 60;
		END

		SELECT @Delay = CONVERT(CHAR(8), DATEADD(SECOND, @Wait, 0), 108);
		WAITFOR DELAY @Delay;
	END
END
GO

-- Load vectorization data into the new tables: Posts
DECLARE @Url VARCHAR(4000) = 'https://ed-testing-resource.openai.azure.com/openai/deployments/text-embedding-3-small/embeddings?api-version=2024-10-21';
DECLARE @Credential SYSNAME = 'https://ed-testing-resource.openai.azure.com/';
DECLARE @ResponseCode INT;
DECLARE @ResponseDetail NVARCHAR(MAX);
DECLARE @PostId INT;
DECLARE @Title NVARCHAR(MAX);
DECLARE @Body NVARCHAR(MAX);
DECLARE @Tags NVARCHAR(MAX);
DECLARE PostsCursor CURSOR LOCAL STATIC FOR
	SELECT
		Id
	FROM dbo.Posts
	WHERE LEN(Body) > 0 -- Add % filters to run parallel threads
	AND NOT EXISTS (
		SELECT 1 FROM dbo.PostsVectorLink
		WHERE PostsVectorLink.PostId = Posts.Id
		  AND PostsVectorLink.BodyVectorEmbedding IS NOT NULL
		  AND (PostsVectorLink.TitleVectorEmbedding IS NOT NULL OR NULLIF(TRIM(Posts.Title), N'') IS NULL)
		  AND (PostsVectorLink.TagsVectorEmbedding  IS NOT NULL OR NULLIF(TRIM(Posts.Tags),  N'') IS NULL));

OPEN PostsCursor;
FETCH NEXT FROM PostsCursor INTO @PostId

WHILE @@FETCH_STATUS = 0
BEGIN
	SELECT
		@Title = (SELECT JSON_OBJECT('input': t) FROM (SELECT NULLIF(TRIM(Posts.Title), N'')) x(t) WHERE t IS NOT NULL),
		@Body = (SELECT JSON_OBJECT('input': t) FROM (SELECT NULLIF(TRIM(REGEXP_REPLACE(Posts.Body, N'<[^>]+>', N' ')), N'')) x(t) WHERE t IS NOT NULL),
		@Tags = (SELECT JSON_OBJECT('input': t) FROM (SELECT NULLIF(TRIM(REPLACE(REPLACE(Posts.Tags, N'<', N''), N'>', N' ')), N'')) x(t) WHERE t IS NOT NULL)
	FROM dbo.Posts
	WHERE Posts.Id = @PostId;

	IF @Title IS NOT NULL
	BEGIN
		EXEC @ResponseCode = dbo.GetEmbedding
			 @Url = @Url,
			 @Credential = @Credential,
			 @Timeout = 230,
			 @Payload = @Title,
			 @Response = @ResponseDetail OUTPUT,
			 @MaxAttempts = 8;

		IF @ResponseCode = 0 -- Success!
		BEGIN
			MERGE INTO dbo.PostsVectorLink AS TARGET
			USING (
				SELECT
					@PostId AS PostId,
					CAST(ResponseJSON.Embedding AS VECTOR(1536)) AS TitleVectorEmbedding
				FROM OPENJSON(@ResponseDetail, '$.result.data')
					WITH ([index] INT '$.index', Embedding NVARCHAR(MAX) '$.embedding' AS JSON) ResponseJSON) AS SOURCE
			ON (SOURCE.PostId = TARGET.PostId)
			WHEN NOT MATCHED BY TARGET
				THEN INSERT
					(PostId, TitleVectorEmbedding, BodyVectorEmbedding, TagsVectorEmbedding)
				VALUES (
					SOURCE.PostId,
					SOURCE.TitleVectorEmbedding,
					NULL, -- BodyVectorEmbedding
					NULL) -- TagsVectorEmbedding
			WHEN MATCHED AND (CAST(SOURCE.TitleVectorEmbedding AS NVARCHAR(MAX)) IS DISTINCT FROM CAST(TARGET.TitleVectorEmbedding AS NVARCHAR(MAX)))
				THEN UPDATE
					SET TitleVectorEmbedding = ISNULL(SOURCE.TitleVectorEmbedding, TARGET.TitleVectorEmbedding);
		END
		ELSE -- Failure!
		BEGIN
			INSERT INTO dbo.VectorEmbeddingResponse
				(PostId, CommentId, ColumnName, HttpCode, Response, ResponseTime)
			SELECT
				@PostId,
				NULL AS CommentId,
				'Title' AS ColumnName,
				@ResponseCode AS HttpCode,
				@ResponseDetail AS Response,
				GETUTCDATE() AS ResponseTime;
		END
	END

	IF @Body IS NOT NULL
	BEGIN
		EXEC @ResponseCode = dbo.GetEmbedding
			 @Url = @Url,
			 @Credential = @Credential,
			 @Timeout = 230,
			 @Payload = @Body,
			 @Response = @ResponseDetail OUTPUT,
			 @MaxAttempts = 8;

		IF @ResponseCode = 0 -- Success!
		BEGIN
			MERGE INTO dbo.PostsVectorLink AS TARGET
			USING (
				SELECT
					@PostId AS PostId,
					CAST(ResponseJSON.Embedding AS VECTOR(1536)) AS BodyVectorEmbedding
				FROM OPENJSON(@ResponseDetail, '$.result.data')
					WITH ([index] INT '$.index', Embedding NVARCHAR(MAX) '$.embedding' AS JSON) ResponseJSON) AS SOURCE
			ON (SOURCE.PostId = TARGET.PostId)
			WHEN NOT MATCHED BY TARGET
				THEN INSERT
					(PostId, TitleVectorEmbedding, BodyVectorEmbedding, TagsVectorEmbedding)
				VALUES (
					SOURCE.PostId,
					NULL, -- TitleVectorEmbedding
					SOURCE.BodyVectorEmbedding,
					NULL) -- TagsVectorEmbedding
			WHEN MATCHED AND (CAST(SOURCE.BodyVectorEmbedding AS NVARCHAR(MAX)) IS DISTINCT FROM CAST(TARGET.BodyVectorEmbedding AS NVARCHAR(MAX)))
				THEN UPDATE
					SET BodyVectorEmbedding = ISNULL(SOURCE.BodyVectorEmbedding, TARGET.BodyVectorEmbedding);
		END
		ELSE -- Failure!
		BEGIN
			INSERT INTO dbo.VectorEmbeddingResponse
				(PostId, CommentId, ColumnName, HttpCode, Response, ResponseTime)
			SELECT
				@PostId,
				NULL AS CommentId,
				'Body' AS ColumnName,
				@ResponseCode AS HttpCode,
				@ResponseDetail AS Response,
				GETUTCDATE() AS ResponseTime;
		END
	END

	IF @Tags IS NOT NULL
	BEGIN
		EXEC @ResponseCode = dbo.GetEmbedding
			 @Url = @Url,
			 @Credential = @Credential,
			 @Timeout = 230,
			 @Payload = @Tags,
			 @Response = @ResponseDetail OUTPUT,
			 @MaxAttempts = 8;

		IF @ResponseCode = 0 -- Success!
		BEGIN
			MERGE INTO dbo.PostsVectorLink AS TARGET
			USING (
				SELECT
					@PostId AS PostId,
					CAST(ResponseJSON.Embedding AS VECTOR(1536)) AS TagsVectorEmbedding
				FROM OPENJSON(@ResponseDetail, '$.result.data')
					WITH ([index] INT '$.index', Embedding NVARCHAR(MAX) '$.embedding' AS JSON) ResponseJSON) AS SOURCE
			ON (SOURCE.PostId = TARGET.PostId)
			WHEN NOT MATCHED BY TARGET
				THEN INSERT
					(PostId, TitleVectorEmbedding, BodyVectorEmbedding, TagsVectorEmbedding)
				VALUES (
					SOURCE.PostId,
					NULL, -- TitleVectorEmbedding
					NULL, -- BodyVectorEmbedding
					SOURCE.TagsVectorEmbedding)
			WHEN MATCHED AND (CAST(SOURCE.TagsVectorEmbedding AS NVARCHAR(MAX)) IS DISTINCT FROM CAST(TARGET.TagsVectorEmbedding AS NVARCHAR(MAX)))
				THEN UPDATE
					SET TagsVectorEmbedding = ISNULL(SOURCE.TagsVectorEmbedding, TARGET.TagsVectorEmbedding);
		END
		ELSE -- Failure!
		BEGIN
			INSERT INTO dbo.VectorEmbeddingResponse
				(PostId, CommentId, ColumnName, HttpCode, Response, ResponseTime)
			SELECT
				@PostId,
				NULL AS CommentId,
				'Tags' AS ColumnName,
				@ResponseCode AS HttpCode,
				@ResponseDetail AS Response,
				GETUTCDATE() AS ResponseTime;
		END
	END

	FETCH NEXT FROM PostsCursor INTO @PostId
END

CLOSE PostsCursor;
DEALLOCATE PostsCursor;
GO

-- Cleanup
DELETE FROM dbo.Posts
WHERE Posts.Id NOT IN (SELECT PostsVectorLink.PostId FROM dbo.PostsVectorLink)
AND posts.Id NOT IN (SELECT VectorEmbeddingResponse.PostId FROM dbo.VectorEmbeddingResponse);

DELETE FROM dbo.Comments
WHERE Comments.PostId NOT IN (SELECT Id FROM dbo.Posts);

-- With data loaded, add vector indexes:
CREATE VECTOR INDEX VIX_PostsVectorLink_TitleVectorEmbedding
	ON dbo.PostsVectorLink (TitleVectorEmbedding)
	WITH (METRIC = 'cosine', TYPE = 'DiskANN');
GO
CREATE VECTOR INDEX VIX_PostsVectorLink_BodyVectorEmbedding
	ON dbo.PostsVectorLink (BodyVectorEmbedding)
	WITH (METRIC = 'cosine', TYPE = 'DiskANN');
GO
CREATE VECTOR INDEX VIX_PostsVectorLink_TagsVectorEmbedding
	ON dbo.PostsVectorLink (TagsVectorEmbedding)
	WITH (METRIC = 'cosine', TYPE = 'DiskANN');
GO

-- Load vectorization data into the new tables: Comments
DECLARE @Url VARCHAR(4000) = 'https://ed-testing-resource.openai.azure.com/openai/deployments/text-embedding-3-small/embeddings?api-version=2024-10-21';
DECLARE @Credential SYSNAME = 'https://ed-testing-resource.openai.azure.com/';
DECLARE @ResponseCode INT;
DECLARE @ResponseDetail NVARCHAR(MAX);
DECLARE @CommentId INT;
DECLARE @Text NVARCHAR(MAX);
DECLARE CommentsCursor CURSOR LOCAL STATIC FOR
	SELECT
		Id
	FROM dbo.Comments
	WHERE LEN([Text]) > 0
	AND NOT EXISTS (
		SELECT 1 FROM dbo.CommentsVectorLink
		WHERE CommentsVectorLink.CommentId = Comments.Id
		  AND CommentsVectorLink.TextVectorEmbedding IS NOT NULL);

OPEN CommentsCursor;
FETCH NEXT FROM CommentsCursor INTO @CommentId

WHILE @@FETCH_STATUS = 0
BEGIN
	SELECT
		@Text = (SELECT JSON_OBJECT('input': t) FROM (SELECT NULLIF(TRIM(Comments.[Text]), N'')) x(t) WHERE t IS NOT NULL)
	FROM dbo.Comments
	WHERE Comments.Id = @CommentId;

	IF @Text IS NOT NULL
	BEGIN
		EXEC @ResponseCode = dbo.GetEmbedding
			 @Url = @Url,
			 @Credential = @Credential,
			 @Timeout = 230,
			 @Payload = @Text,
			 @Response = @ResponseDetail OUTPUT,
			 @MaxAttempts = 8;

		IF @ResponseCode = 0 -- Success!
		BEGIN
			MERGE INTO dbo.CommentsVectorLink AS TARGET
			USING (
				SELECT
					@CommentId AS CommentId,
					CAST(ResponseJSON.Embedding AS VECTOR(1536)) AS TextVectorEmbedding
				FROM OPENJSON(@ResponseDetail, '$.result.data')
					WITH ([index] INT '$.index', Embedding NVARCHAR(MAX) '$.embedding' AS JSON) ResponseJSON) AS SOURCE
			ON (SOURCE.CommentId = TARGET.CommentId)
			WHEN NOT MATCHED BY TARGET
				THEN INSERT
					(CommentId, TextVectorEmbedding)
				VALUES (
					SOURCE.CommentId,
					SOURCE.TextVectorEmbedding)
			WHEN MATCHED AND (CAST(SOURCE.TextVectorEmbedding AS NVARCHAR(MAX)) IS DISTINCT FROM CAST(TARGET.TextVectorEmbedding AS NVARCHAR(MAX)))
				THEN UPDATE
					SET TARGET.TextVectorEmbedding = ISNULL(SOURCE.TextVectorEmbedding, TARGET.TextVectorEmbedding);
		END
		ELSE -- Failure!
		BEGIN
			INSERT INTO dbo.VectorEmbeddingResponse
				(PostId, CommentId, ColumnName, HttpCode, Response, ResponseTime)
			SELECT
				NULL AS PostId,
				@CommentId AS CommentId,
				'Text' AS ColumnName,
				@ResponseCode AS HttpCode,
				@ResponseDetail AS Response,
				GETUTCDATE() AS ResponseTime;
		END
	END

	FETCH NEXT FROM CommentsCursor INTO @CommentId
END

CLOSE CommentsCursor;
DEALLOCATE CommentsCursor;

CREATE VECTOR INDEX VIX_CommentsVectorLink_TextVectorEmbedding
	ON dbo.CommentsVectorLink (TextVectorEmbedding)
	WITH (METRIC = 'cosine', TYPE = 'DiskANN');
GO
/***************************************************************************
****************************************************************************
***************************************************************************/
SELECT TOP 100 * FROM dbo.Posts;
SELECT TOP 100 * FROM dbo.PostsVectorLink;
SELECT TOP 100 * FROM dbo.Comments;
SELECT TOP 100 * FROM dbo.CommentsVectorLink;

SELECT * FROM dbo.VectorEmbeddingResponse;
/***************************************************************************
****************************************************************************
***************************************************************************/

-- Demo vector search for a given search string in the body of Stack Overflow posts
DECLARE @SearchText NVARCHAR(MAX);
DECLARE @Url VARCHAR(4000) = 'https://ed-testing-resource.openai.azure.com/openai/deployments/text-embedding-3-small/embeddings?api-version=2024-10-21';
DECLARE @Credential SYSNAME = 'https://ed-testing-resource.openai.azure.com/';
DECLARE @ResponseDetail NVARCHAR(MAX);

SELECT @SearchText = JSON_OBJECT('input':'StringBuffer memory object');
DECLARE @SearchVector VECTOR(1536);

EXEC dbo.GetEmbedding
		@Url = @Url,
		@Credential = @Credential,
		@Timeout = 230,
		@Payload = @SearchText,
		@Response = @ResponseDetail OUTPUT,
		@MaxAttempts = 8;

SELECT @SearchVector = CAST(VECTOR_EMBEDDING.embedding AS VECTOR(1536))
FROM OPENJSON(@ResponseDetail, '$.result.data')
        WITH ([index] int '$.index', embedding nvarchar(max) '$.embedding' AS JSON) VECTOR_EMBEDDING;
		
SELECT @ResponseDetail;
SELECT @SearchVector;

SELECT TOP (10)
	Posts.Title,
	Posts.Body,
	Posts.Tags,
	PostsVectorTable.BodyVectorEmbedding,
    SEARCH_RESULTS.distance
FROM VECTOR_SEARCH(
        TABLE = PostsVectorLink AS PostsVectorTable,
        COLUMN = BodyVectorEmbedding,
        SIMILAR_TO = @SearchVector,
        METRIC = 'cosine',
		TOP_N = 10) AS SEARCH_RESULTS
INNER JOIN dbo.Posts
ON Posts.Id = PostsVectorTable.PostId
ORDER BY SEARCH_RESULTS.distance;
GO

-- Demo a typo
DECLARE @SearchText NVARCHAR(MAX);
DECLARE @Url VARCHAR(4000) = 'https://ed-testing-resource.openai.azure.com/openai/deployments/text-embedding-3-small/embeddings?api-version=2024-10-21';
DECLARE @Credential SYSNAME = 'https://ed-testing-resource.openai.azure.com/';
DECLARE @ResponseDetail NVARCHAR(MAX);

SELECT @SearchText = JSON_OBJECT('input':'StringBffer memory object');
DECLARE @SearchVector VECTOR(1536);

EXEC dbo.GetEmbedding
		@Url = @Url,
		@Credential = @Credential,
		@Timeout = 230,
		@Payload = @SearchText,
		@Response = @ResponseDetail OUTPUT,
		@MaxAttempts = 8;

SELECT @SearchVector = CAST(VECTOR_EMBEDDING.embedding AS VECTOR(1536))
FROM OPENJSON(@ResponseDetail, '$.result.data')
        WITH ([index] int '$.index', embedding nvarchar(max) '$.embedding' AS JSON) VECTOR_EMBEDDING;
		
SELECT @ResponseDetail;
SELECT @SearchVector;

SELECT TOP (10)
	Posts.Title,
	Posts.Body,
	Posts.Tags,
	PostsVectorTable.BodyVectorEmbedding,
    SEARCH_RESULTS.distance
FROM VECTOR_SEARCH(
        TABLE = PostsVectorLink AS PostsVectorTable,
        COLUMN = BodyVectorEmbedding,
        SIMILAR_TO = @SearchVector,
        METRIC = 'cosine',
		TOP_N = 10) AS SEARCH_RESULTS
INNER JOIN dbo.Posts
ON Posts.Id = PostsVectorTable.PostId
ORDER BY SEARCH_RESULTS.distance;
GO
/***************************************************************************
****************************************************************************
***************************************************************************/

-- Demo vector search for a string search across all 3 posts fields: Title, Body, and Tags
DECLARE @SearchText NVARCHAR(MAX);
DECLARE @Url VARCHAR(4000) = 'https://ed-testing-resource.openai.azure.com/openai/deployments/text-embedding-3-small/embeddings?api-version=2024-10-21';
DECLARE @Credential SYSNAME = 'https://ed-testing-resource.openai.azure.com/';
DECLARE @ResponseDetail NVARCHAR(MAX);

SELECT @SearchText = JSON_OBJECT('input':'StringBuffer memory object');
DECLARE @SearchVector VECTOR(1536);

EXEC dbo.GetEmbedding
		@Url = @Url,
		@Credential = @Credential,
		@Timeout = 230,
		@Payload = @SearchText,
		@Response = @ResponseDetail OUTPUT,
		@MaxAttempts = 8;

SELECT @SearchVector = CAST(VECTOR_EMBEDDING.embedding AS VECTOR(1536))
FROM OPENJSON(@ResponseDetail, '$.result.data')
        WITH ([index] INT '$.index', embedding NVARCHAR(MAX) '$.embedding' AS JSON) VECTOR_EMBEDDING;

SELECT TOP (10)
	Posts.Title,
	Posts.Body,
	Posts.Tags,
    SEARCH_RESULTS.distance
FROM VECTOR_SEARCH(
        TABLE = PostsVectorLink AS PostsVectorTable,
        COLUMN = BodyVectorEmbedding,
        SIMILAR_TO = @SearchVector,
        METRIC = 'cosine',
		TOP_N = 10) AS SEARCH_RESULTS
INNER JOIN dbo.Posts
ON Posts.Id = PostsVectorTable.PostId
UNION
SELECT TOP (10)
	Posts.Title,
	Posts.Body,
	Posts.Tags,
    SEARCH_RESULTS.distance
FROM VECTOR_SEARCH(
        TABLE = PostsVectorLink AS PostsVectorTable,
        COLUMN = TitleVectorEmbedding,
        SIMILAR_TO = @SearchVector,
        METRIC = 'cosine',
		TOP_N = 10) AS SEARCH_RESULTS
INNER JOIN dbo.Posts
ON Posts.Id = PostsVectorTable.PostId
UNION
SELECT TOP (10)
	Posts.Title,
	Posts.Body,
	Posts.Tags,
    SEARCH_RESULTS.distance
FROM VECTOR_SEARCH(
        TABLE = PostsVectorLink AS PostsVectorTable,
        COLUMN = TagsVectorEmbedding,
        SIMILAR_TO = @SearchVector,
        METRIC = 'cosine',
		TOP_N = 10) AS SEARCH_RESULTS
INNER JOIN dbo.Posts
ON Posts.Id = PostsVectorTable.PostId
ORDER BY SEARCH_RESULTS.distance;
-- Note that 30 rows were returned 
GO
/***************************************************************************
****************************************************************************
***************************************************************************/

-- Demo vector search for a string search across all 3 posts fields: Title, Body, and Tags
-- This version has a unified response, rather than 10 separate rankings for each field
DECLARE @SearchText NVARCHAR(MAX);
DECLARE @Url VARCHAR(4000) = 'https://ed-testing-resource.openai.azure.com/openai/deployments/text-embedding-3-small/embeddings?api-version=2024-10-21';
DECLARE @Credential SYSNAME = 'https://ed-testing-resource.openai.azure.com/';
DECLARE @ResponseDetail NVARCHAR(MAX);

SELECT @SearchText = JSON_OBJECT('input':'StringBuffer memory object');
DECLARE @SearchVector VECTOR(1536);

EXEC dbo.GetEmbedding
		@Url = @Url,
		@Credential = @Credential,
		@Timeout = 230,
		@Payload = @SearchText,
		@Response = @ResponseDetail OUTPUT,
		@MaxAttempts = 8;

SELECT @SearchVector = CAST(VECTOR_EMBEDDING.embedding AS VECTOR(1536))
FROM OPENJSON(@ResponseDetail, '$.result.data')
        WITH ([index] INT '$.index', embedding NVARCHAR(MAX) '$.embedding' AS JSON) VECTOR_EMBEDDING;

WITH CTE_SEARCH_RESULTS AS (
	SELECT TOP (10)
		Posts.Title,
		Posts.Body,
		Posts.Tags,
		SEARCH_RESULTS.distance
	FROM VECTOR_SEARCH(
			TABLE = PostsVectorLink AS PostsVectorTable,
			COLUMN = BodyVectorEmbedding,
			SIMILAR_TO = @SearchVector,
			METRIC = 'cosine',
			TOP_N = 10) AS SEARCH_RESULTS
	INNER JOIN dbo.Posts
	ON Posts.Id = PostsVectorTable.PostId
	UNION
	SELECT TOP (10)
		Posts.Title,
		Posts.Body,
		Posts.Tags,
		SEARCH_RESULTS.distance
	FROM VECTOR_SEARCH(
			TABLE = PostsVectorLink AS PostsVectorTable,
			COLUMN = TitleVectorEmbedding,
			SIMILAR_TO = @SearchVector,
			METRIC = 'cosine',
			TOP_N = 10) AS SEARCH_RESULTS
	INNER JOIN dbo.Posts
	ON Posts.Id = PostsVectorTable.PostId
	UNION
	SELECT TOP (10)
		Posts.Title,
		Posts.Body,
		Posts.Tags,
		SEARCH_RESULTS.distance
	FROM VECTOR_SEARCH(
			TABLE = PostsVectorLink AS PostsVectorTable,
			COLUMN = TagsVectorEmbedding,
			SIMILAR_TO = @SearchVector,
			METRIC = 'cosine',
			TOP_N = 10) AS SEARCH_RESULTS
	INNER JOIN dbo.Posts
	ON Posts.Id = PostsVectorTable.PostId)
SELECT TOP 10
	*
FROM CTE_SEARCH_RESULTS
ORDER BY CTE_SEARCH_RESULTS.distance ASC;
GO
/***************************************************************************
****************************************************************************
***************************************************************************/

-- Demo vector search for a string search across 4 fields in multiple tables
DECLARE @SearchText NVARCHAR(MAX);
DECLARE @Url VARCHAR(4000) = 'https://ed-testing-resource.openai.azure.com/openai/deployments/text-embedding-3-small/embeddings?api-version=2024-10-21';
DECLARE @Credential SYSNAME = 'https://ed-testing-resource.openai.azure.com/';
DECLARE @ResponseDetail NVARCHAR(MAX);

SELECT @SearchText = JSON_OBJECT('input':'StringBuffer memory object');
DECLARE @SearchVector VECTOR(1536);

EXEC dbo.GetEmbedding
		@Url = @Url,
		@Credential = @Credential,
		@Timeout = 230,
		@Payload = @SearchText,
		@Response = @ResponseDetail OUTPUT,
		@MaxAttempts = 8;

SELECT @SearchVector = CAST(VECTOR_EMBEDDING.embedding AS VECTOR(1536))
FROM OPENJSON(@ResponseDetail, '$.result.data')
        WITH ([index] INT '$.index', embedding NVARCHAR(MAX) '$.embedding' AS JSON) VECTOR_EMBEDDING;

WITH CTE_SEARCH_RESULTS AS (
	SELECT TOP (10)
		Posts.Title,
		Posts.Body,
		Posts.Tags,
		NULL AS CommentText,
		SEARCH_RESULTS.distance
	FROM VECTOR_SEARCH(
			TABLE = PostsVectorLink AS PostsVectorTable,
			COLUMN = BodyVectorEmbedding,
			SIMILAR_TO = @SearchVector,
			METRIC = 'cosine',
			TOP_N = 10) AS SEARCH_RESULTS
	INNER JOIN dbo.Posts
	ON Posts.Id = PostsVectorTable.PostId
	UNION
	SELECT TOP (10)
		Posts.Title,
		Posts.Body,
		Posts.Tags,
		NULL AS CommentText,
		SEARCH_RESULTS.distance
	FROM VECTOR_SEARCH(
			TABLE = PostsVectorLink AS PostsVectorTable,
			COLUMN = TitleVectorEmbedding,
			SIMILAR_TO = @SearchVector,
			METRIC = 'cosine',
			TOP_N = 10) AS SEARCH_RESULTS
	INNER JOIN dbo.Posts
	ON Posts.Id = PostsVectorTable.PostId
	UNION
	SELECT TOP (10)
		Posts.Title,
		Posts.Body,
		Posts.Tags,
		NULL AS CommentText,
		SEARCH_RESULTS.distance
	FROM VECTOR_SEARCH(
			TABLE = PostsVectorLink AS PostsVectorTable,
			COLUMN = TagsVectorEmbedding,
			SIMILAR_TO = @SearchVector,
			METRIC = 'cosine',
			TOP_N = 10) AS SEARCH_RESULTS
	INNER JOIN dbo.Posts
	ON Posts.Id = PostsVectorTable.PostId
	UNION
	SELECT TOP (10)
		Posts.Title,
		Posts.Body,
		Posts.Tags,
		Comments.[Text] AS CommentText,
		SEARCH_RESULTS.distance
	FROM VECTOR_SEARCH(
			TABLE = CommentsVectorLink AS CommentsVectorTable,
			COLUMN = TextVectorEmbedding,
			SIMILAR_TO = @SearchVector,
			METRIC = 'cosine',
			TOP_N = 10) AS SEARCH_RESULTS
	INNER JOIN dbo.Comments
	ON Comments.Id = CommentsVectorTable.CommentId
	INNER JOIN dbo.Posts
	ON Posts.Id = Comments.PostId)
SELECT TOP 10
	*
FROM CTE_SEARCH_RESULTS
ORDER BY CTE_SEARCH_RESULTS.distance ASC;
GO
/***************************************************************************
****************************************************************************
***************************************************************************/

-- Demo using a dynamic row count
DECLARE @RowCount INT = 25;
DECLARE @SearchText NVARCHAR(MAX);
DECLARE @Url VARCHAR(4000) = 'https://ed-testing-resource.openai.azure.com/openai/deployments/text-embedding-3-small/embeddings?api-version=2024-10-21';
DECLARE @Credential SYSNAME = 'https://ed-testing-resource.openai.azure.com/';
DECLARE @ResponseDetail NVARCHAR(MAX);

SELECT @SearchText = JSON_OBJECT('input':'StringBuffer memory object');
DECLARE @SearchVector VECTOR(1536);

EXEC dbo.GetEmbedding
		@Url = @Url,
		@Credential = @Credential,
		@Timeout = 230,
		@Payload = @SearchText,
		@Response = @ResponseDetail OUTPUT,
		@MaxAttempts = 8;

SELECT @SearchVector = CAST(VECTOR_EMBEDDING.embedding AS VECTOR(1536))
FROM OPENJSON(@ResponseDetail, '$.result.data')
        WITH ([index] INT '$.index', embedding NVARCHAR(MAX) '$.embedding' AS JSON) VECTOR_EMBEDDING;

WITH CTE_SEARCH_RESULTS AS (
	SELECT TOP (@RowCount)
		Posts.Title,
		Posts.Body,
		Posts.Tags,
		NULL AS CommentText,
		SEARCH_RESULTS.distance
	FROM VECTOR_SEARCH(
			TABLE = PostsVectorLink AS PostsVectorTable,
			COLUMN = BodyVectorEmbedding,
			SIMILAR_TO = @SearchVector,
			METRIC = 'cosine',
			TOP_N = @RowCount) AS SEARCH_RESULTS
	INNER JOIN dbo.Posts
	ON Posts.Id = PostsVectorTable.PostId
	UNION
	SELECT TOP (@RowCount)
		Posts.Title,
		Posts.Body,
		Posts.Tags,
		NULL AS CommentText,
		SEARCH_RESULTS.distance
	FROM VECTOR_SEARCH(
			TABLE = PostsVectorLink AS PostsVectorTable,
			COLUMN = TitleVectorEmbedding,
			SIMILAR_TO = @SearchVector,
			METRIC = 'cosine',
			TOP_N = @RowCount) AS SEARCH_RESULTS
	INNER JOIN dbo.Posts
	ON Posts.Id = PostsVectorTable.PostId
	UNION
	SELECT TOP (@RowCount)
		Posts.Title,
		Posts.Body,
		Posts.Tags,
		NULL AS CommentText,
		SEARCH_RESULTS.distance
	FROM VECTOR_SEARCH(
			TABLE = PostsVectorLink AS PostsVectorTable,
			COLUMN = TagsVectorEmbedding,
			SIMILAR_TO = @SearchVector,
			METRIC = 'cosine',
			TOP_N = @RowCount) AS SEARCH_RESULTS
	INNER JOIN dbo.Posts
	ON Posts.Id = PostsVectorTable.PostId
	UNION
	SELECT TOP (@RowCount)
		Posts.Title,
		Posts.Body,
		Posts.Tags,
		Comments.[Text] AS CommentText,
		SEARCH_RESULTS.distance
	FROM VECTOR_SEARCH(
			TABLE = CommentsVectorLink AS CommentsVectorTable,
			COLUMN = TextVectorEmbedding,
			SIMILAR_TO = @SearchVector,
			METRIC = 'cosine',
			TOP_N = @RowCount) AS SEARCH_RESULTS
	INNER JOIN dbo.Comments
	ON Comments.Id = CommentsVectorTable.CommentId
	INNER JOIN dbo.Posts
	ON Posts.Id = Comments.PostId)
SELECT TOP (@RowCount)
	*
FROM CTE_SEARCH_RESULTS
ORDER BY CTE_SEARCH_RESULTS.distance ASC;
GO
/***************************************************************************
****************************************************************************
***************************************************************************/