# Copy this file to config.psd1 (same folder) and edit the values.
# config.psd1 is git-ignored. It holds NO secrets: AWS keys live in your AWS CLI profile,
# app keys live in app\.env, and the optional GitHub token lives in its own file.
@{
    # ---- AWS ----
    AwsProfile      = 'crag-deploy'        # AWS CLI profile. deploy.ps1 asks for keys if it doesn't exist yet.
    Region          = 'ap-south-1'         # Mumbai. Any region works.
    InstanceType    = 't3.micro'           # free-tier eligible for old and new accounts
    VolumeSizeGb    = 16                   # free tier covers up to 30 GB of EBS
    NamePrefix      = 'banking-crag'       # used to name/tag everything this script creates
    AmiId           = ''                   # empty = latest official Ubuntu 24.04 LTS for the region

    # Who can reach the server
    AllowedHttpCidr = '0.0.0.0/0'          # who can open the app (port 80). Use 'x.x.x.x/32' to restrict.
    AllowedSshCidr  = 'auto'               # 'auto' = only your current public IP can SSH in (port 22)

    # ---- Code ----
    GitRepoUrl      = 'https://github.com/<your-user>/<your-repo>.git'
    GitBranch       = 'main'
    GitTokenFile    = ''                   # PRIVATE repo only: path to a text file holding a GitHub token (read-only scope)

    # ---- App secrets ----
    AppEnvFile      = '..\..\app\.env'     # relative to this folder; copied to the server over SSH
}
