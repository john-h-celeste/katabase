# Katabase
RAG app built using Docker and mostly off the shelf tools

Click [here](/docs/citations.md) to see project citations

___

1. Go to [Google Cloud Console](https://console.cloud.google.com/)
2. Click on the Cloud Shell Console in the top right (commandline icon)

3. To import the current repository, input the following command:
```bash
REPO=https://github.com/john-h-celeste/katabase.git
DIR=katabase
BRANCH=rvtest
PROJ=<PROJECT ID>

if [ -d "$DIR/.git" ]; then
	git -C "$DIR" fetch origin && git -C "$DIR" checkout "$BRANCH" && git -C "$DIR" pull origin "$BRANCH"
else
	git clone --branch "$BRANCH" "$REPO" "$DIR"
fi

cd "$DIR"
chmod +x deploy.sh
./deploy.sh "$PROJ" "$BRANCH"
```

Replace ```*<PROJECT ID>*``` with the actual google cloud project id you have.

It will take a few minutes for everything to be installed before you can use it.

After the repo is deployed, the output should include the IP of the webapp (i.e. http://xxx.xxx.xxx). Go to it in your browser,
and you should be able to use the webapp. 

____

To access the Grafana dashboard:

Either press the button on the webapp, or add ```*/grafana*``` to the web url.

username: admin

To see the password, execute: ```*gcloud secrets versions access latest --secret grafana-admin-password --project <PROJECT ID>*``` in the active cloud shell (should output the password).

Replace ```*<PROJECT ID>*``` with the actual google cloud project id you have.

____

To update the repo:
```bash
cd ~/katabase && git pull && ./deploy.sh <PROJECT ID>
```

Replace ```*<PROJECT ID>*``` with the actual google cloud project id you have.

____

**Do NOT use ```rm -rf``` on the github repo UNLESS you use this command first; otherwise, the sequence will break and you will have to remove lingering elements (the vm, secrets, etc) manually!**

To remove the contents of the repo from gcp:
```bash
cd ~/katabase && ./deploy.sh <PROJECT ID> --destroy --yes
```

Replace ```*<PROJECT ID>*``` with the actual google cloud project id you have.

