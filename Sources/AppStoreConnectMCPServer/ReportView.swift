import MCP

enum ReportView {
    static let uri = "ui://reports/status.html"
    static let tools: Set<String> = [
        "asc_ci_failure_report", "asc_ci_failure_report_with_logs", "asc_ci_latest_failure",
        "asc_submission_status", "asc_testflight_build_status",
    ]

    static func resource() throws -> UIResource {
        try UIResource(uri: uri, name: "status", html: html, title: "Build and release details", ui: .init(prefersBorder: true))
    }

    static let html = #"""
        <!doctype html>
        <html lang="en"><meta charset="utf-8"><title>Build and release details</title>
        <style>
        :root{color-scheme:light dark;font:14px/1.5 system-ui}
        body{margin:16px;overflow-wrap:anywhere}h1{font-size:19px;margin:0 0 8px}
        details{border-top:1px solid #8885;padding:10px 0}summary{cursor:pointer;font-weight:600}
        p{margin:8px 0;white-space:pre-wrap}main{max-height:420px;overflow:auto}
        </style>
        <main aria-live="polite">Waiting for report…</main>
        <script>
        const root=document.querySelector("main")
        function add(parent,tag,text){
          const el=document.createElement(tag)
          el.textContent=text
          parent.append(el)
          return el
        }
        function render(result){
          root.replaceChildren()
          if(result.isError){add(root,"p","Report unavailable. See the tool response.");return}
          const data=result.structuredContent??JSON.parse(result.content[0].text)
          const report=data.report??data
          if(report.failedActions){
            add(root,"h1","Build run "+report.buildRunID)
            add(root,"p",report.failedActions.length+" unsuccessful actions")
            for(const a of report.failedActions){
              const row=add(root,"details","")
              add(row,"summary",(a.name??a.id)+" · "+a.issues.length+" issues · "+a.failedTests.length+" failed tests")
              for(const i of a.issues)add(row,"p",[i.path,i.line,i.message].filter(Boolean).join(" · "))
              for(const t of a.failedTests)add(row,"p",[t.className,t.name,t.message].filter(Boolean).join(" · "))
              for(const f of data.logFindingsByAction?.[a.id]?.findings??[])add(row,"p",f.message)
            }
          }else if(data.bundleID){
            add(root,"h1",data.bundleID)
            add(root,"p",data.diagnosis)
            add(root,"p",data.needsDeveloperAction?"Developer action needed":"No action flagged")
            if(data.buildAttached!=null)add(root,"p",data.buildAttached?"Build attached":"No build attached")
          }else if(data.workflowsScanned!=null){
            add(root,"h1","No failed run found")
            add(root,"p",data.workflowsScanned+" workflows checked")
          }else{
            add(root,"h1",data.found?"TestFlight · "+(data.build?.attributes?.version??data.build?.id):"No build found")
            const beta=data.betaDetail?.attributes
            for(const value of [beta?.internalBuildState,beta?.externalBuildState,data.note])if(value)add(root,"p",value)
            for(const item of data.whatToTest??[])add(root,"p",item.attributes?.whatsNew??"")
          }
        }
        function send(message){parent.postMessage({jsonrpc:"2.0",...message},"*")}
        addEventListener("message",event=>{
          const msg=event.data
          if(event.source!==parent||msg?.jsonrpc!=="2.0")return
          if(msg.id===1&&msg.result)send({method:"ui/notifications/initialized",params:{}})
          if(msg.method==="ui/notifications/tool-result"){
            try{render(msg.params)}catch{root.textContent="See the tool response for details."}
          }
        })
        send({id:1,method:"ui/initialize",params:{appInfo:{name:"Reports",version:"1.0.0"},appCapabilities:{},protocolVersion:"2026-01-26"}})
        </script></html>
        """#
}
