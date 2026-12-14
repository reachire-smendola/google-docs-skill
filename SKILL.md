---
name: google-docs
description: Manage Google Docs and Google Drive, including native Google Docs suggestions (tracked changes for review), direct edits, Markdown formatting, tables, and Drive upload/download/share/search.
category: productivity
version: 1.4.0
key_capabilities: read-with-images, read-ranges, create-from-markdown, insert-from-markdown, tables, formatted text, highlights, text colors, Drive upload/download/share/search
when_to_use: Document content operations, formatted document creation from Markdown, tables, Drive file management, sharing files
---

# Google Docs & Drive Management Skill

## Purpose

Manage Google Docs documents and Google Drive files with comprehensive operations:

**Google Docs:**
- Read document content and structure
- Read document content WITH IMAGES (downloads inline images to disk)
- Read paragraph ranges with Google Docs indices for annotation
- Insert and append text
- Find and replace text
- Basic text formatting (bold, italic, underline, highlight, text color)
- Insert page breaks
- Create new documents
- Delete content ranges
- Get document structure (headings)
- Insert inline images from URLs

**Google Drive:**
- Upload files to Drive
- Download files from Drive
- Search and list files
- Share files with users or publicly
- Create folders
- Move, copy, and delete files
- Get file metadata

**Integration**: The drive_manager.rb script shares OAuth credentials with docs_manager.rb

**📚 Additional Resources**:
- See `references/integration-patterns.md` for complete workflow examples
- See `references/troubleshooting.md` for error handling and debugging
- See `references/cli-patterns.md` for CLI interface design rationale

## When to Use This Skill

Use this skill when:
- User requests to read or view a Google Doc
- User wants to create a new document
- User wants to edit document content
- User requests text formatting or modifications
- User asks about document structure or headings
- User wants to find and replace text
- Keywords: "Google Doc", "document", "edit doc", "format text", "insert text"

**📋 Discovering Your Documents**:
To list or search for documents, use drive_manager.rb:
```bash
# List recent documents
scripts/drive_manager.rb search \
  --query "mimeType='application/vnd.google-apps.document'" \
  --max-results 50

# Search by name
scripts/drive_manager.rb search \
  --query "name contains 'Report' and mimeType='application/vnd.google-apps.document'"
```

## Core Workflows

### Suggest changes for review

When asked to suggest or track edits **in a Google Doc**, use only `suggest-*` for writes.
These create native suggestions that reviewers can accept or reject. Never fall back to direct edits.
If asked only for feedback in chat, leave the document untouched.

First run `scripts/docs_manager.rb read-ranges abc123`. It returns first-tab body paragraphs with
pending suggestions inline. Use the returned `revision_id` when available to prevent stale edits.
Indices count UTF-16 code units (an emoji can occupy two); `end_index` is exclusive.
For paragraphs with inline objects, use `text_ranges` for exact text positions. The paragraph
`text` contains U+FFFC markers for non-text positions. Don't strip them or suggest text edits across them.
Exclude the paragraph's trailing newline when changing just its text.

For example, if a paragraph starts at 10 with “fast”, choose the appropriate command below.
Each example is independent; substitute the actual document and revision IDs.

```bash
echo '{"document_id":"abc123","revision_id":"REV","start_index":10,"end_index":14,"text":"quick"}' | scripts/docs_manager.rb suggest-replace
echo '{"document_id":"abc123","revision_id":"REV","index":10,"text":"very "}' | scripts/docs_manager.rb suggest-insert
echo '{"document_id":"abc123","revision_id":"REV","start_index":10,"end_index":14}' | scripts/docs_manager.rb suggest-delete
echo '{"document_id":"abc123","revision_id":"REV","text":"\nNext steps"}' | scripts/docs_manager.rb suggest-append
```

Use plain text. Re-read ranges before the next proposal. If a save is unconfirmed, inspect the
document before retrying: Google may have already applied part of the request.

### 1. Read Document

**Read full document content**:
```bash
scripts/docs_manager.rb read <document_id>
```

**Read document WITH IMAGES (includes inline images)**:
```bash
scripts/docs_manager.rb read-with-images <document_id>
```
This downloads embedded inline images from Google-hosted content URLs to `~/.google-docs-skill/doc_images/`.
It never fetches original source URLs. Check `images` for paths, positions, and individual download errors.

**Get document structure (headings)**:
```bash
scripts/docs_manager.rb structure <document_id>
```

**Read paragraph ranges for annotation**:
```bash
scripts/docs_manager.rb read-ranges <document_id>
```
Returns ordinary body paragraphs and headings with Google Docs `start_index` and `end_index`. Empty paragraphs and tables are not included.

**Output**:
- Full text content with paragraphs
- Document metadata (title, revision ID)
- Heading structure with levels and positions

### 2. Create Documents

**Create new document (plain text)**:
```bash
echo '{
  "title": "Project Proposal",
  "content": "Initial plain text content..."
}' | scripts/docs_manager.rb create
```

**Create document from Markdown (RECOMMENDED)**:
```bash
echo '{
  "title": "Project Proposal",
  "markdown": "# Project Proposal\n\n## Overview\n\nThis is **bold** and *italic* text.\n\n- Bullet point 1\n- Bullet point 2\n\n| Column 1 | Column 2 |\n|----------|----------|\n| Data 1   | Data 2   |"
}' | scripts/docs_manager.rb create-from-markdown
```

**Supported Markdown Features**:
- Headings: `#`, `##`, `###` → Google Docs HEADING_1, HEADING_2, HEADING_3
- Bold: `**text**`
- Italic: `*text*`
- Code: `` `text` `` → Courier New with grey background
- Bullet lists: `- item` or `* item`
- Numbered lists: `1. item`
- Checkboxes: `- [ ] unchecked` and `- [x] checked`
- Horizontal rules: `---`
- Tables: `| col1 | col2 |` (with separator row)

**Document ID**:
- Returned in response for future operations
- Use with drive_manager.rb for sharing/organizing

### 3. Insert and Append Text

**Insert plain text at specific position**:
```bash
echo '{
  "document_id": "abc123",
  "text": "This text will be inserted at the beginning.\n\n",
  "index": 1
}' | scripts/docs_manager.rb insert
```

**Insert formatted Markdown (RECOMMENDED)**:
```bash
echo '{
  "document_id": "abc123",
  "markdown": "## New Section\n\nThis has **bold** and *italic* formatting.\n\n- Item 1\n- Item 2",
  "index": 1
}' | scripts/docs_manager.rb insert-from-markdown
```

**Append text to end of document**:
```bash
echo '{
  "document_id": "abc123",
  "text": "\n\nThis text will be appended to the end."
}' | scripts/docs_manager.rb append
```

**Index Positions**:
- Document starts at index 1
- Use `read` command to see current content
- Use `structure` command to find heading positions
- End of document: use `append` instead of calculating index
- For `insert-from-markdown`, omit index to append at end

### 4. Find and Replace

**Simple find and replace**:
```bash
echo '{
  "document_id": "abc123",
  "find": "old text",
  "replace": "new text"
}' | scripts/docs_manager.rb replace
```

**Case-sensitive replacement**:
```bash
echo '{
  "document_id": "abc123",
  "find": "IMPORTANT",
  "replace": "CRITICAL",
  "match_case": true
}' | scripts/docs_manager.rb replace
```

**Replace all occurrences**:
- Automatically replaces all matches
- Returns count of replacements made
- Use for bulk text updates

### 5. Text Formatting

**Format text range (bold)**:
```bash
echo '{
  "document_id": "abc123",
  "start_index": 1,
  "end_index": 20,
  "bold": true
}' | scripts/docs_manager.rb format
```

**Multiple formatting options**:
```bash
echo '{
  "document_id": "abc123",
  "start_index": 50,
  "end_index": 100,
  "bold": true,
  "italic": true,
  "underline": true
}' | scripts/docs_manager.rb format
```

**Highlight text**:
```bash
echo '{
  "document_id": "abc123",
  "start_index": 100,
  "end_index": 150,
  "highlight": "yellow"
}' | scripts/docs_manager.rb format
```

**Blue highlight**:
```bash
echo '{
  "document_id": "abc123",
  "start_index": 150,
  "end_index": 200,
  "highlight": "blue"
}' | scripts/docs_manager.rb format
```

**Clear highlight**:
```bash
echo '{
  "document_id": "abc123",
  "start_index": 100,
  "end_index": 200,
  "highlight": false
}' | scripts/docs_manager.rb format
```

**Color text**:
```bash
echo '{
  "document_id": "abc123",
  "start_index": 200,
  "end_index": 240,
  "color": "blue"
}' | scripts/docs_manager.rb format
```

**Clear text color**:
```bash
echo '{
  "document_id": "abc123",
  "start_index": 200,
  "end_index": 240,
  "color": null
}' | scripts/docs_manager.rb format
```

**Formatting Options**:
- `bold`: true/false
- `italic`: true/false
- `underline`: true/false
- `highlight`: `yellow`, `blue`, `green`, `pink`, `gray`, or false/null to clear
- `color`: `blue`, `green`, `red`, `orange`, `gray`, or false/null to clear
- All options are independent and can be combined

### 6. Page Breaks

**Insert page break**:
```bash
echo '{
  "document_id": "abc123",
  "index": 500
}' | scripts/docs_manager.rb page-break
```

**Use Cases**:
- Separate document sections
- Start new content on fresh page
- Organize long documents

### 7. Delete Content

**Delete text range**:
```bash
echo '{
  "document_id": "abc123",
  "start_index": 100,
  "end_index": 200
}' | scripts/docs_manager.rb delete
```

**Clear entire document**:
```bash
# Read document first to get end index
scripts/docs_manager.rb read abc123

# Then delete all content (start at 1, end at last index - 1)
echo '{
  "document_id": "abc123",
  "start_index": 1,
  "end_index": 500
}' | scripts/docs_manager.rb delete
```

### 8. Insert Images

**Insert image from URL**:
```bash
echo '{
  "document_id": "abc123",
  "image_url": "https://storage.googleapis.com/bucket/image.png"
}' | scripts/docs_manager.rb insert-image
```

**Insert image with specific size**:
```bash
echo '{
  "document_id": "abc123",
  "image_url": "https://storage.googleapis.com/bucket/image.png",
  "width": 400,
  "height": 300
}' | scripts/docs_manager.rb insert-image
```

**Insert image at specific position**:
```bash
echo '{
  "document_id": "abc123",
  "image_url": "https://storage.googleapis.com/bucket/image.png",
  "index": 100
}' | scripts/docs_manager.rb insert-image
```

**Image URL Requirements**:
- URL must be publicly accessible (Google Docs fetches the image)
- Supported formats: PNG, JPEG, GIF
- SVG is NOT supported - convert to PNG first
- For private images, upload to GCS and make public, or use signed URLs

**Sizing Tips**:
- To fit page width with default margins: use `width: 468` (points)
- Specifying only width will auto-scale height proportionally
- Specifying only height will auto-scale width proportionally
- 1 inch = 72 points

### 9. Insert Tables

**Insert empty table**:
```bash
echo '{
  "document_id": "abc123",
  "rows": 3,
  "cols": 4
}' | scripts/docs_manager.rb insert-table
```

**Insert table with data**:
```bash
echo '{
  "document_id": "abc123",
  "rows": 3,
  "cols": 2,
  "data": [
    ["Header 1", "Header 2"],
    ["Row 1 Col 1", "Row 1 Col 2"],
    ["Row 2 Col 1", "Row 2 Col 2"]
  ]
}' | scripts/docs_manager.rb insert-table
```

**Insert table at specific position**:
```bash
echo '{
  "document_id": "abc123",
  "rows": 2,
  "cols": 3,
  "index": 100,
  "data": [["A", "B", "C"], ["1", "2", "3"]]
}' | scripts/docs_manager.rb insert-table
```

**Note**: Both `create-from-markdown` and `insert-from-markdown` support tables and report `tables_inserted`:
```markdown
| Column 1 | Column 2 | Column 3 |
|----------|----------|----------|
| Data 1   | Data 2   | Data 3   |
```

## Natural Language Examples

### User Says: "Read the content of this Google Doc: abc123"
```bash
scripts/docs_manager.rb read abc123
```

### User Says: "Read a Google Doc and include images"
```bash
scripts/docs_manager.rb read-with-images abc123
```
Use this when the user wants to see images embedded in the document. Images are downloaded to `~/.google-docs-skill/doc_images/`.

### User Says: "Create a new document called 'Meeting Notes' with the text 'Attendees: John, Sarah'"
```bash
echo '{
  "title": "Meeting Notes",
  "content": "Attendees: John, Sarah"
}' | scripts/docs_manager.rb create
```

### User Says: "Add 'Next Steps' section to the end of document abc123"
```bash
echo '{
  "document_id": "abc123",
  "text": "\n\n## Next Steps\n\n- Review proposals\n- Schedule follow-up"
}' | scripts/docs_manager.rb append
```

### User Says: "Replace all instances of 'Q3' with 'Q4' in document abc123"
```bash
echo '{
  "document_id": "abc123",
  "find": "Q3",
  "replace": "Q4"
}' | scripts/docs_manager.rb replace
```

### User Says: "Make the first 50 characters of document abc123 bold"
For 50 plain ASCII characters starting at index 1:
```bash
echo '{
  "document_id": "abc123",
  "start_index": 1,
  "end_index": 51,
  "bold": true
}' | scripts/docs_manager.rb format
```

### User Says: "Highlight the first paragraph yellow"
```bash
scripts/docs_manager.rb read-ranges abc123
echo '{"document_id":"abc123","start_index":1,"end_index":50,"highlight":"yellow"}' | scripts/docs_manager.rb format
```

## Understanding Document Index Positions

**Index System**:
- Index 1 = start of the document body. End indices are exclusive.
- Count UTF-16 code units, including spaces, newlines, and inline object markers.
- Never calculate positions from `read` output; it flattens document structure.
- Use `read-ranges` to get exact paragraph start/end indices for annotations
- Use `structure` to find heading positions

**Finding Positions**:
1. Use `read-ranges` to locate the paragraph and any `text_ranges`.
2. Add the UTF-16 length of the preceding text to the applicable range's `start_index`.
3. Or use heading structure for section starts
4. Remember: index 1 = very beginning

**Example**:
```
"Hello World\n\nSecond paragraph"

Index 1: "H" (start)
Index 12: "\n" (first newline)
Index 14: "S" (start of "Second")
Index 30: exclusive end of the shown text
```

## Google Drive Operations

The `drive_manager.rb` script provides comprehensive Google Drive file management.

### Upload Files

```bash
# Upload a file to Drive root
scripts/drive_manager.rb upload --file ./document.pdf

# Upload to specific folder
scripts/drive_manager.rb upload --file ./diagram.excalidraw --folder-id abc123

# Upload with custom name
scripts/drive_manager.rb upload --file ./local.txt --name "Remote Name.txt"
```

### Download Files

```bash
# Download a file
scripts/drive_manager.rb download --file-id abc123 --output ./local_copy.pdf

# Export Google Doc as PDF
scripts/drive_manager.rb download --file-id abc123 --output ./doc.pdf --export-as pdf

# Export Google Sheet as CSV
scripts/drive_manager.rb download --file-id abc123 --output ./data.csv --export-as csv
```

### Search and List Files

```bash
# List recent files
scripts/drive_manager.rb list --max-results 20

# Search by name
scripts/drive_manager.rb search --query "name contains 'Report'"

# Search by type
scripts/drive_manager.rb search --query "mimeType='application/vnd.google-apps.document'"

# Search in folder
scripts/drive_manager.rb search --query "'folder_id' in parents"

# Combine queries
scripts/drive_manager.rb search --query "name contains '.excalidraw' and modifiedTime > '2024-01-01'"
```

### Share Files

Specify a recipient. Only use `--type anyone` when public sharing is explicitly requested.

```bash
# Share with specific user (reader)
scripts/drive_manager.rb share --file-id abc123 --email user@example.com --role reader

# Share with write access
scripts/drive_manager.rb share --file-id abc123 --email user@example.com --role writer

# Make publicly accessible (anyone with link)
scripts/drive_manager.rb share --file-id abc123 --type anyone --role reader

# Share with entire domain
scripts/drive_manager.rb share --file-id abc123 --type domain --domain example.com --role reader
```

### Folder Management

```bash
# Create a folder
scripts/drive_manager.rb create-folder --name "Project Documents"

# Create folder inside another folder
scripts/drive_manager.rb create-folder --name "Diagrams" --parent-id abc123

# Move file to folder
scripts/drive_manager.rb move --file-id file123 --folder-id folder456
```

### Other Operations

```bash
# Get file metadata
scripts/drive_manager.rb get-metadata --file-id abc123

# Copy a file
scripts/drive_manager.rb copy --file-id abc123 --name "Copy of Document"

# Update file content (replace)
scripts/drive_manager.rb update --file-id abc123 --file ./new_content.pdf

# Delete file (moves to trash)
scripts/drive_manager.rb delete --file-id abc123
```

### Output Format

All commands return JSON with consistent structure:
```json
{
  "status": "success",
  "operation": "upload",
  "file": {
    "id": "1abc...",
    "name": "document.pdf",
    "mime_type": "application/pdf",
    "web_view_link": "https://drive.google.com/file/d/1abc.../view",
    "web_content_link": "https://drive.google.com/uc?id=1abc...",
    "created_time": "2024-01-15T10:30:00Z",
    "modified_time": "2024-01-15T10:30:00Z",
    "size": 12345
  }
}
```

---

## Integration Workflows

### Create and Organize Documents

```bash
# Step 1: Create document (returns document_id)
echo '{"title":"Report"}' | scripts/docs_manager.rb create
# Returns: {"document_id": "abc123"}

# Step 2: Add content
echo '{"document_id":"abc123","text":"# Report\n\nContent here"}' | scripts/docs_manager.rb insert

# Step 3: Organize in folder
scripts/drive_manager.rb move --file-id abc123 --folder-id [folder_id]

# Step 4: Share with team
scripts/drive_manager.rb share --file-id abc123 --email team@company.com --role writer
```

### Export Document to PDF

```bash
scripts/drive_manager.rb download --file-id abc123 --output ./report.pdf --export-as pdf
```

### Excalidraw Diagrams Workflow

For creating and managing Excalidraw diagrams, see the `excalidraw-diagrams` skill which integrates with drive_manager.rb for:
- Uploading .excalidraw files to Drive
- Getting shareable edit URLs for Excalidraw web
- Round-trip editing between AI and human

## Prerequisites

Before running any command, verify the environment is ready. **Do not use `bundle check` or `bundle exec`** — they are not needed at runtime.

### 1. Check Ruby

```bash
ruby --version
```

Expected: Ruby 3.0 or newer.

### 2. Check vendored gems

Gems are vendored into `vendor/bundle/` and load automatically via `scripts/_bootstrap.rb`. Verify they exist:

```bash
ls vendor/bundle/ruby/*/gems/google-apis-docs_v1-*/lib
```

If this fails (directory not found), gems were never installed. Set them up once:

```bash
gem install bundler && bundle install
```

After that one-time setup, all commands work with plain `ruby` — no `bundle` needed.

### 3. Check OAuth credentials

```bash
ls ~/.google-docs-skill/client_secret.json
```

If this file doesn't exist, run the setup wizard: `ruby scripts/setup_auth.rb`. All commands will fail with a clear error until credentials are configured.

## Authentication Setup

This skill uses OAuth 2.0 to access Google Docs and Drive. Credentials **must** be configured before using any command — the skill will not operate without them, and will direct you to set them up.

The quickest way to get set up is the guided wizard:

```bash
ruby scripts/setup_auth.rb
```

This walks you through creating OAuth credentials in Google Cloud Console, then runs the auth flow.

Alternatively, follow the manual steps below.

### Step 1: Create a Google Cloud Project

1. Go to [Google Cloud Console](https://console.cloud.google.com/)
2. Create a new project (or select an existing one)
3. Note the project name — you'll use it in the consent screen

### Step 2: Enable Required APIs

1. Navigate to **APIs & Services > Library**
2. Search for and enable each of these APIs:
   - **Google Docs API**
   - **Google Drive API**
   - **Google Sheets API**
   - **Google Calendar API**
   - **People API**
   - **Gmail API**

### Step 3: Configure OAuth Consent Screen

1. Go to **APIs & Services > OAuth consent screen**
2. Choose **External** user type (unless you have a Google Workspace organization)
3. Fill in the required fields:
   - **App name**: e.g. "Google Docs CLI"
   - **User support email**: your email
   - **Developer contact email**: your email
4. Click **Save and Continue** through Scopes and Test Users screens (no changes needed)

### Step 4: Create OAuth Client Credentials

1. Go to **APIs & Services > Credentials**
2. Click **+ Create Credentials > OAuth client ID**
3. Choose **Desktop application** as the Application type
4. Give it a name (e.g. "CLI Desktop Client")
5. Click **Create**

### Step 5: Save Credentials

1. In the dialog that appears, click **Download JSON**
2. Save the downloaded file as:
   ```
   ~/.google-docs-skill/client_secret.json
   ```

### Step 6: Run the OAuth Flow

```bash
ruby scripts/docs_manager.rb auth
```

- A URL will be printed — open it in your browser
- Sign in to Google and authorize all requested permissions
- The callback will be handled automatically on localhost:3000
- On success, the token is saved to `~/.google-docs-skill/token.json`

For a guided walkthrough, run the setup helper instead:
```bash
ruby scripts/setup_auth.rb
```

**Shared with Other Google Skills**:
- Uses same OAuth credentials and token at `~/.google-docs-skill/`
- Shares token with email, calendar, contacts, drive, and sheets skills

**Re-authorization**:
- Token automatically refreshes when expired
- If refresh fails, re-run `docs_manager.rb auth`
- All Google skills will work after single re-auth

## Bundled Resources

### Scripts

**`scripts/docs_manager.rb`**
- Comprehensive Google Docs API wrapper
- All document operations: read, create, insert, append, replace, format, delete
- Document structure analysis (headings)
- Automatic token refresh
- Shared OAuth with other Google skills

**Operations**:
- `read`: View document content
- `read-with-images`: View document content AND download inline images to disk
- `read-ranges`: View ordinary body paragraph ranges for annotation
- `structure`: Get document headings and structure
- `insert`: Insert plain text at specific index
- `insert-from-markdown`: Insert formatted markdown content
- `append`: Append text to end
- `replace`: Find and replace text
- `format`: Apply text formatting (bold, italic, underline, highlight, text color)
- `page-break`: Insert page break
- `create`: Create new document (plain text)
- `create-from-markdown`: Create document with formatted markdown
- `delete`: Delete content range
- `insert-image`: Insert inline image from URL
- `insert-table`: Insert table with optional data

**Output Format**:
- JSON with `status: 'success'` or `status: 'error'`
- Document operations return document_id and revision_id
- See script help: `scripts/docs_manager.rb --help`

### References

**`references/docs_operations.md`**
- Complete operation reference
- Parameter documentation
- Index position examples
- Common workflows

**`references/formatting_guide.md`**
- Text formatting options
- Style guidelines
- Document structure best practices
- Heading hierarchy

### Examples

**`examples/sample_operations.md`**
- Common document operations
- Workflow examples
- Index calculation examples
- Integration with drive_manager.rb for file operations

## Error Handling

**Authentication Error**:
```json
{
  "status": "error",
  "code": "AUTH_ERROR",
  "message": "Token refresh failed: ..."
}
```
**Action**: Guide user through re-authorization

**Document Not Found**:
```json
{
  "status": "error",
  "code": "API_ERROR",
  "message": "Document not found"
}
```
**Action**: Verify document ID, check permissions

**Invalid Index**:
```json
{
  "status": "error",
  "code": "API_ERROR",
  "message": "Invalid index position"
}
```
**Action**: Read document to verify current length, adjust index

**API Error**:
```json
{
  "status": "error",
  "code": "API_ERROR",
  "message": "Failed to update document: ..."
}
```
**Action**: Display error to user, suggest troubleshooting steps

## Best Practices

### Document Creation
1. Always provide meaningful title
2. Add initial content when creating for better context
3. Save returned document_id for future operations
4. Use drive_manager.rb to organize and share

### Text Insertion
1. Read document first to understand current structure
2. Use `structure` command to find heading positions
3. Index 1 = start of document
4. Use `append` for adding to end (simpler than calculating index)
5. Include newlines (\n) for proper formatting

### Find and Replace
1. Test pattern match first on small section
2. Use case-sensitive matching for precise replacements
3. Returns count of replacements made
4. Cannot undo - consider reading document first for backup

### Text Formatting
1. Calculate index positions carefully
2. Read document to verify text location
3. Can combine bold, italic, underline
4. Formatting applies to exact character range

### Document Structure
1. Use heading structure for navigation
2. Insert page breaks between major sections
3. Maintain consistent formatting throughout
4. Use `structure` command to validate hierarchy

## Quick Reference

**Read document**:
```bash
scripts/docs_manager.rb read <document_id>
```

**Read document WITH images** (downloads inline images to `~/.google-docs-skill/doc_images/`):
```bash
scripts/docs_manager.rb read-with-images <document_id>
```

**Read paragraph ranges**:
```bash
scripts/docs_manager.rb read-ranges <document_id>
```

**Create document from Markdown (RECOMMENDED)**:
```bash
echo '{"title":"My Doc","markdown":"# Heading\n\nParagraph with **bold**."}' | scripts/docs_manager.rb create-from-markdown
```

**Create document (plain text)**:
```bash
echo '{"title":"My Doc","content":"Initial text"}' | scripts/docs_manager.rb create
```

**Insert formatted Markdown**:
```bash
echo '{"document_id":"abc123","markdown":"## Section\n\n- Item 1\n- Item 2"}' | scripts/docs_manager.rb insert-from-markdown
```

**Insert plain text at beginning**:
```bash
echo '{"document_id":"abc123","text":"New text","index":1}' | scripts/docs_manager.rb insert
```

**Append to end**:
```bash
echo '{"document_id":"abc123","text":"Appended text"}' | scripts/docs_manager.rb append
```

**Find and replace**:
```bash
echo '{"document_id":"abc123","find":"old","replace":"new"}' | scripts/docs_manager.rb replace
```

**Format text**:
```bash
echo '{"document_id":"abc123","start_index":1,"end_index":50,"bold":true}' | scripts/docs_manager.rb format
```

**Highlight text**:
```bash
echo '{"document_id":"abc123","start_index":1,"end_index":50,"highlight":"yellow"}' | scripts/docs_manager.rb format
```

**Color text**:
```bash
echo '{"document_id":"abc123","start_index":1,"end_index":50,"color":"blue"}' | scripts/docs_manager.rb format
```

**Clear highlight**:
```bash
echo '{"document_id":"abc123","start_index":1,"end_index":50,"highlight":false}' | scripts/docs_manager.rb format
```

**Clear text color**:
```bash
echo '{"document_id":"abc123","start_index":1,"end_index":50,"color":null}' | scripts/docs_manager.rb format
```

**Get document structure**:
```bash
scripts/docs_manager.rb structure <document_id>
```

**Insert table**:
```bash
echo '{"document_id":"abc123","rows":3,"cols":2,"data":[["A","B"],["1","2"],["3","4"]]}' | scripts/docs_manager.rb insert-table
```

**Insert image from URL**:
```bash
echo '{"document_id":"abc123","image_url":"https://example.com/image.png"}' | scripts/docs_manager.rb insert-image
```

## Example Workflow: Creating and Editing a Report

1. **Create document with formatted content**:
   ```bash
   echo '{
     "title": "Q4 Report",
     "markdown": "# Q4 Report\n\n## Executive Summary\n\nRevenue increased **25%** over Q3 targets.\n\n## Key Metrics\n\n| Metric | Q3 | Q4 |\n|--------|-----|-----|\n| Revenue | $1M | $1.25M |\n| Users | 10K | 15K |\n\n## Next Steps\n\n- [ ] Finalize budget\n- [ ] Schedule review meeting\n- [x] Complete analysis"
   }' | scripts/docs_manager.rb create-from-markdown
   # Returns: {"document_id": "abc123"}
   ```

2. **Add more content later**:
   ```bash
   echo '{
     "document_id": "abc123",
     "markdown": "\n\n## Appendix\n\nAdditional *details* and **notes** here."
   }' | scripts/docs_manager.rb insert-from-markdown
   ```

3. **Replace text if needed**:
   ```bash
   echo '{
     "document_id": "abc123",
     "find": "Q3",
     "replace": "Q4"
   }' | scripts/docs_manager.rb replace
   ```

4. **Share with team**:
   ```bash
   scripts/drive_manager.rb share --file-id abc123 --email team@company.com --role writer
   ```

## Version History

- **1.4.0** (2026-06-08) - Added `read-ranges` and `format` highlight/text color support, including clearing highlights and text colors.
- **1.3.0** (2026-04-30) - Added `read-with-images` command documentation: downloads inline images to `~/.google-docs-skill/doc_images/` with position data for correlation.
- **1.2.0** (2025-12-25) - Added markdown support documentation: `create-from-markdown`, `insert-from-markdown`, `insert-table` commands. Supports headings, bold, italic, code, lists, checkboxes, tables, and horizontal rules.
- **1.1.0** (2025-12-20) - Added Google Drive operations via drive_manager.rb: upload, download, search, list, share, move, copy, delete, folder management. Integrated with excalidraw-diagrams skill for diagram workflows.
- **1.0.0** (2025-11-10) - Initial Google Docs skill with full document operations: read, create, insert, append, replace, format, page breaks, structure analysis. Shared OAuth token with email, calendar, contacts, drive, and sheets skills.

---

**Dependencies**: See `Gemfile`. Vendored gems load automatically via `scripts/_bootstrap.rb`. For first-time setup: `gem install bundler && bundle install`.
