import json, sys
text = open(sys.argv[1]).read().split("\n", 1)[1]
report = json.loads(text)
print(report.get("exception"), report.get("termination"), report.get("asi"))
thread = report["threads"][report.get("faultingThread", 0)]
for frame in thread["frames"][:30]:
    image = report["usedImages"][frame["imageIndex"]].get("name")
    print(image, frame.get("symbol"), frame.get("sourceFile"), frame.get("sourceLine"))
