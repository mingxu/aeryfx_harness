#include <windows.h>
#include <commdlg.h>
#include <shellapi.h>
#include <mmsystem.h>
#include <dwmapi.h>
#include <uxtheme.h>

#include "pluginterfaces/gui/iplugview.h"
#include "pluginterfaces/vst/ivstaudioprocessor.h"
#include "pluginterfaces/vst/ivsteditcontroller.h"
#include "pluginterfaces/vst/ivstprocesscontext.h"
#include "public.sdk/source/vst/hosting/hostclasses.h"
#include "public.sdk/source/vst/hosting/module.h"
#include "public.sdk/source/vst/hosting/parameterchanges.h"
#include "public.sdk/source/vst/hosting/plugprovider.h"
#include "public.sdk/source/vst/hosting/processdata.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <filesystem>
#include <fstream>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

namespace
{
namespace fs=std::filesystem;
using namespace Steinberg;
using namespace Steinberg::Vst;
using VST3::Hosting::Module;
constexpr int EditorTop=154, FooterHeight=108, Inset=18, BlockFrames=256;
enum Command { OpenPlugin=100, OpenAudio, OpenKey, Render, Dry, Wet, Loop, Stop, Reveal, ClearKey,
               Rescan, Effects, Appearance };

struct Wave
{
  uint32_t rate=0, channels=0;
  std::vector<float> samples;
  size_t frames() const {return samples.size()/channels;}
};

uint32_t number(const uint8_t* data,int count)
{
  uint32_t result=0;
  for(int i=0;i<count;++i) result|=uint32_t(data[i])<<(8*i);
  return result;
}

Wave readWave(const fs::path& path)
{
  std::ifstream file(path,std::ios::binary|std::ios::ate);
  const auto length=file.tellg();
  if(length<44||length>500*1024*1024) throw std::runtime_error("Choose a RIFF WAV smaller than 500 MiB.");
  std::vector<uint8_t> bytes(static_cast<size_t>(length));
  file.seekg(0);
  if(!file.read(reinterpret_cast<char*>(bytes.data()),length)) throw std::runtime_error("Could not read WAV.");
  const auto tag=[&](size_t offset,std::string_view id){return std::equal(id.begin(),id.end(),bytes.begin()+offset);};
  if(!tag(0,"RIFF")||!tag(8,"WAVE")) throw std::runtime_error("File is not a RIFF WAV.");
  const uint8_t* fmt=nullptr;
  const uint8_t* audio=nullptr;
  size_t audioBytes=0;
  for(size_t pos=12;pos+8<=bytes.size();)
  {
    const auto size=number(bytes.data()+pos+4,4);
    if(size>bytes.size()-(pos+8)) throw std::runtime_error("Incomplete WAV chunk.");
    if(tag(pos,"fmt ")&&size>=16) fmt=bytes.data()+pos+8;
    if(tag(pos,"data")) {audio=bytes.data()+pos+8;audioBytes=size;}
    pos+=8+size+(size%2);
  }
  if(!fmt||!audio) throw std::runtime_error("Missing WAV format or audio chunk.");
  Wave wave;
  const auto encoding=number(fmt,2), bits=number(fmt+14,2);
  wave.channels=number(fmt+2,2);wave.rate=number(fmt+4,4);
  if(wave.channels<1||wave.channels>2||wave.rate<8000||wave.rate>384000||
     !((encoding==1&&(bits==16||bits==24||bits==32))||(encoding==3&&bits==32)))
    throw std::runtime_error("Use mono or stereo PCM or 32-bit floating-point WAV.");
  const auto stride=bits/8;
  if(!audioBytes||audioBytes%(stride*wave.channels)) throw std::runtime_error("Invalid WAV frame count.");
  wave.samples.resize(audioBytes/stride);
  for(size_t i=0;i<wave.samples.size();++i)
  {
    const auto raw=number(audio+i*stride,stride);
    if(encoding==3) wave.samples[i]=std::bit_cast<float>(raw);
    else
    {
      const auto signedValue=std::bit_cast<int32_t>(raw<<(32-bits));
      wave.samples[i]=static_cast<float>(signedValue/2147483648.);
    }
    if(!std::isfinite(wave.samples[i])) wave.samples[i]=0;
  }
  return wave;
}

void writeWave(const fs::path& path,const Wave& wave)
{
  std::ofstream file(path,std::ios::binary|std::ios::trunc);
  const auto size=static_cast<uint32_t>(wave.samples.size()*2);
  const auto write=[&](uint32_t v,int n) {
    for(int i=0;i<n;++i) file.put(static_cast<char>(v>>(8*i)));
  };
  file.write("RIFF",4);write(36+size,4);file.write("WAVEfmt ",8);write(16,4);write(1,2);
  write(wave.channels,2);write(wave.rate,4);write(wave.rate*wave.channels*2,4);
  write(wave.channels*2,2);write(16,2);file.write("data",4);write(size,4);
  for(const auto sample:wave.samples)
    write(static_cast<uint16_t>(std::lround(std::clamp(sample,-1.f,1.f)*32767)),2);
  file.close();
  if(!file) throw std::runtime_error("Could not write output WAV.");
}

class Handler final: public U::Implements<U::Directly<IComponentHandler>>
{
public:
  tresult PLUGIN_API beginEdit(ParamID) override {return kResultOk;}
  tresult PLUGIN_API endEdit(ParamID) override {return kResultOk;}
  tresult PLUGIN_API restartComponent(int32 flags) override
  {return flags&kReloadComponent?kNotImplemented:kResultOk;}
  tresult PLUGIN_API performEdit(ParamID id,ParamValue value) override
  {pending[id]=value;return kResultOk;}
  std::map<ParamID,ParamValue> pending;
};

void layoutEditor(HWND viewport)
{
  const auto editor=GetWindow(viewport,GW_CHILD);
  if(!editor)return;
  RECT client{},content{};
  GetClientRect(viewport,&client);
  GetWindowRect(editor,&content);
  const auto adjust=[&](int bar,int size,int visible) {
    SCROLLINFO scroll{sizeof(SCROLLINFO),SIF_RANGE|SIF_PAGE|SIF_POS,0,std::max(0,size-1),
                      static_cast<UINT>(std::max(0,visible))};
    scroll.nPos=GetScrollPos(viewport,bar);
    SetScrollInfo(viewport,bar,&scroll,TRUE);
    return GetScrollPos(viewport,bar);
  };
  const auto x=adjust(SB_HORZ,content.right-content.left,client.right);
  const auto y=adjust(SB_VERT,content.bottom-content.top,client.bottom);
  GetClientRect(viewport,&client);
  const auto paddedX=std::max(0L,(client.right-(content.right-content.left))/2);
  const auto paddedY=std::max(0L,(client.bottom-(content.bottom-content.top))/2);
  SetWindowPos(editor,nullptr,paddedX-x,paddedY-y,0,0,SWP_NOSIZE|SWP_NOZORDER|SWP_NOACTIVATE);
}

LRESULT CALLBACK editorViewportProc(HWND viewport,UINT message,WPARAM wp,LPARAM lp)
{
  if(message==WM_SIZE)layoutEditor(viewport);
  if(message==WM_VSCROLL||message==WM_HSCROLL)
  {
    const auto bar=message==WM_VSCROLL?SB_VERT:SB_HORZ;
    SCROLLINFO scroll{sizeof(SCROLLINFO),SIF_ALL};
    GetScrollInfo(viewport,bar,&scroll);
    switch(LOWORD(wp))
    {
      case SB_LINEUP: scroll.nPos-=30;break;
      case SB_LINEDOWN: scroll.nPos+=30;break;
      case SB_PAGEUP: scroll.nPos-=static_cast<int>(scroll.nPage);break;
      case SB_PAGEDOWN: scroll.nPos+=static_cast<int>(scroll.nPage);break;
      case SB_THUMBTRACK: scroll.nPos=scroll.nTrackPos;break;
      default: return 0;
    }
    SetScrollInfo(viewport,bar,&scroll,TRUE);
    layoutEditor(viewport);
    return 0;
  }
  return DefWindowProcW(viewport,message,wp,lp);
}

class Frame final: public U::Implements<U::Directly<IPlugFrame>>
{
public:
  explicit Frame(HWND parent):parent_(parent) {}
  tresult PLUGIN_API resizeView(IPlugView* view,ViewRect* size) override
  {
    if(!view||!size||size->getWidth()<=0||size->getHeight()<=0)return kInvalidArgument;
    setContainerSize(*size);
    return view->onSize(size);
  }

  void setContainerSize(const ViewRect& size) const
  {
    SetWindowPos(parent_,nullptr,0,0,size.getWidth(),size.getHeight(),SWP_NOMOVE|SWP_NOZORDER|SWP_NOACTIVATE);
    layoutEditor(GetParent(parent_));
  }

  void fitViewport(IPlugView& view) const
  {
    if(view.canResize()!=kResultTrue)return;
    const auto viewport=GetParent(parent_);
    RECT client{};
    GetClientRect(viewport,&client);
    const auto dpi=GetDpiForWindow(viewport);
    const auto styles=GetWindowLongPtrW(viewport,GWL_STYLE);
    // Negotiate against the unscrolled viewport so old scrollbars do not reduce the offer.
    const int width=client.right+((styles&WS_VSCROLL)?GetSystemMetricsForDpi(SM_CXVSCROLL,dpi):0);
    const int height=client.bottom+((styles&WS_HSCROLL)?GetSystemMetricsForDpi(SM_CYHSCROLL,dpi):0);
    if(width<=0||height<=0)return;
    ViewRect requested{0,0,width,height},current{};
    if(view.checkSizeConstraint(&requested)!=kResultTrue||view.getSize(&current)!=kResultTrue)return;
    if(requested.getWidth()<=0||requested.getHeight()<=0)return;
    if(current.getWidth()!=requested.getWidth()||current.getHeight()!=requested.getHeight())
    {
      if(view.onSize(&requested)!=kResultTrue)return;
      if(view.getSize(&current)!=kResultTrue)current=requested;
    }
    setContainerSize(current);
  }

private:
  HWND parent_;
};

class Host final
{
public:
  bool open(const fs::path& path, HWND parent)
  {
    std::string error;
    const auto utf8=path.u8string();
    module=Module::create(std::string(utf8.begin(),utf8.end()),error);
    if(!module) throw std::runtime_error(error);
    context=owned(new HostApplication);
    module->getFactory().setHostContext(context);
    PluginContextFactory::instance().setPluginContext(context);
    for(const auto& info:module->getFactory().classInfos())
    {
      if(info.category()!=kVstAudioEffectClass) continue;
      provider=std::make_unique<PlugProvider>(module->getFactory(),info);
      if(!provider->initialize()) break;
      controller=provider->getControllerPtr();
      processor=U::cast<IAudioProcessor>(provider->getComponentPtr());
      if(!processor) break;
      if(controller)
      {
        handler=owned(new Handler);
        controller->setComponentHandler(handler);
        editor=owned(controller->createView(ViewType::kEditor));
        if(editor&&editor->isPlatformTypeSupported(kPlatformTypeHWND)==kResultOk)
        {
          if(parent)
          {
            frame=owned(new Frame(parent));
            editor->setFrame(frame);
            ViewRect r{};
            if(editor->getSize(&r)==kResultOk) frame->setContainerSize(r);
            attached=editor->attached(parent,kPlatformTypeHWND)==kResultOk;
          }
        }
      }
      return true;
    }
    return false;
  }

  void fitEditor()
  {
    if(attached)frame->fitViewport(*editor);
  }

  ~Host()
  {
    if(editor)
    {
      if(attached) editor->removed();
      editor->setFrame(nullptr);
    }
    if(controller) controller->setComponentHandler(nullptr);
  }

  Wave render(const Wave& input,const Wave* key)
  {
    auto component=provider->getComponentPtr();
    const auto ni=component->getBusCount(kAudio,kInput),no=component->getBusCount(kAudio,kOutput);
    if(ni<1||no<1) throw std::runtime_error("The VST3 needs audio input and output.");
    if(key&&key->rate!=input.rate) throw std::runtime_error("The sidechain sample rate must match the main WAV.");
    std::vector<SpeakerArrangement> in(ni),out(no);
    for(int i=0;i<ni;++i) processor->getBusArrangement(kInput,i,in[i]);
    for(int i=0;i<no;++i) processor->getBusArrangement(kOutput,i,out[i]);
    in[0]=out[0]=input.channels==1?SpeakerArr::kMono:SpeakerArr::kStereo;
    int keyBus=-1;
    if(key)
    {
      for(int i=1;i<ni;++i)
      {
        BusInfo bus{};
        if(component->getBusInfo(kAudio,kInput,i,bus)==kResultOk&&bus.busType==kAux) {keyBus=i;break;}
      }
      if(keyBus<0) throw std::runtime_error("The selected VST3 has no sidechain bus.");
      in[keyBus]=key->channels==1?SpeakerArr::kMono:SpeakerArr::kStereo;
    }
    if(processor->setBusArrangements(in.data(),ni,out.data(),no)!=kResultOk)
      throw std::runtime_error("The VST3 rejected this channel layout.");
    for(int i=0;i<ni;++i) component->activateBus(kAudio,kInput,i,i==0||i==keyBus);
    for(int i=0;i<no;++i) component->activateBus(kAudio,kOutput,i,i==0);
    ProcessSetup setup{kOffline,kSample32,BlockFrames,static_cast<double>(input.rate)};
    if(processor->setupProcessing(setup)!=kResultOk||component->setActive(true)!=kResultOk)
      throw std::runtime_error("The VST3 could not prepare for audio.");
    struct Reset {IComponent& c; IAudioProcessor& p; ~Reset(){p.setProcessing(false);c.setActive(false);}} reset{*component,*processor};
    const auto started=processor->setProcessing(true);
    if(started!=kResultOk&&started!=kNotImplemented) throw std::runtime_error("The VST3 could not start processing.");

    HostProcessData process;
    process.prepare(*component,0,kSample32);
    ProcessContext clock{};
    clock.sampleRate=input.rate;
    clock.tempo=120;
    clock.state=ProcessContext::kPlaying|ProcessContext::kTempoValid|ProcessContext::kContTimeValid;
    ParameterChanges changes;
    process.processMode=kOffline;
    process.processContext=&clock;
    process.inputParameterChanges=&changes;
    std::array<std::array<float,BlockFrames>,2> main{},aux{},wet{};
    for(unsigned c=0;c<input.channels;++c)
    {
      process.setChannelBuffer(kInput,0,c,main[c].data());
      process.setChannelBuffer(kOutput,0,c,wet[c].data());
    }
    if(key) for(unsigned c=0;c<key->channels;++c) process.setChannelBuffer(kInput,keyBus,c,aux[c].data());

    const auto tail=std::min<uint32_t>(processor->getTailSamples(),input.rate*8);
    const auto latency=std::min<uint32_t>(processor->getLatencySamples(),input.rate*8);
    const auto total=input.frames()+tail+latency;
    Wave output{input.rate,input.channels,std::vector<float>((total-latency)*input.channels)};
    for(size_t i=0;i<total;i+=BlockFrames)
    {
      const auto frames=std::min<size_t>(BlockFrames,total-i);
      for(size_t j=0;j<frames;++j)
      {
        for(unsigned c=0;c<input.channels;++c)
          main[c][j]=i+j<input.frames()?input.samples[(i+j)*input.channels+c]:0;
        if(key) for(unsigned c=0;c<key->channels;++c)
          aux[c][j]=i+j<key->frames()?key->samples[(i+j)*key->channels+c]:0;
      }
      changes.clearQueue();
      if(handler) for(const auto& [id,value]:handler->pending)
      {
        int32 index=0;
        if(auto* queue=changes.addParameterData(id,index)) queue->addPoint(0,value,index);
      }
      for(int32 bus=0;bus<process.numInputs;++bus) process.inputs[bus].silenceFlags=0;
      process.numSamples=static_cast<int32>(frames);
      clock.projectTimeSamples=clock.continousTimeSamples=static_cast<TSamples>(i);
      if(processor->process(process)!=kResultOk) throw std::runtime_error("The VST3 returned an audio processing error.");
      if(handler) handler->pending.clear();
      for(size_t j=0;j<frames;++j)
        if(i+j>=latency) for(unsigned c=0;c<input.channels;++c)
          output.samples[(i+j-latency)*input.channels+c]=std::isfinite(wet[c][j])?wet[c][j]:0;
    }
    return output;
  }

private:
  Module::Ptr module;
  IPtr<HostApplication> context;
  std::unique_ptr<PlugProvider> provider;
  IPtr<IEditController> controller;
  IPtr<IAudioProcessor> processor;
  IPtr<IPlugView> editor;
  IPtr<Handler> handler;
  IPtr<Frame> frame;
  bool attached=false;
};

HWND mainWindow=nullptr, editorViewport=nullptr, pluginParent=nullptr;
HWND status=nullptr, effects=nullptr, appearance=nullptr;
HWND audioLabel=nullptr, keyLabel=nullptr;
HFONT controlFont=nullptr;
std::vector<std::pair<HWND,int>> footer;
std::vector<fs::path> effectPaths;
HBRUSH surface=nullptr;
bool lightTheme=true;
std::unique_ptr<Host> host;
fs::path dry,key,wet,plugin;

void setStatus(const std::wstring& message){SetWindowTextW(status,message.c_str());}

struct ThemeColor
{
  COLORREF light;
  COLORREF dark;
};

constexpr ThemeColor background{RGB(239, 244, 251), RGB(11, 19, 31)};
constexpr ThemeColor text{RGB(23, 36, 59), RGB(240, 245, 250)};
constexpr ThemeColor button{RGB(248, 250, 253), RGB(27, 34, 46)};
constexpr ThemeColor activeButton{RGB(216, 237, 234), RGB(34, 73, 83)};
constexpr ThemeColor border{RGB(185, 199, 215), RGB(51, 70, 93)};

COLORREF theme(ThemeColor color)
{
  return lightTheme ? color.light : color.dark;
}

bool usesLightAppearance()
{
  const auto choice = SendMessageW(appearance, CB_GETCURSEL, 0, 0);
  if (choice == 1 || choice == 2)
    return choice == 1;
  DWORD value = 1, size = sizeof(value);
  RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
               L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &value, &size);
  return value != 0;
}

void refreshAppearance()
{
  lightTheme=usesLightAppearance();
  if(surface) DeleteObject(surface);
  surface=CreateSolidBrush(theme(background));
  const BOOL dark=!lightTheme;
  DwmSetWindowAttribute(mainWindow,20,&dark,sizeof(dark));
  for(auto combo:{effects,appearance})
    SetWindowTheme(combo,lightTheme?L"Explorer":L"DarkMode_Explorer",nullptr);
  RedrawWindow(mainWindow,nullptr,nullptr,RDW_INVALIDATE|RDW_ERASE|RDW_ALLCHILDREN);
}

void refreshEffects()
{
  effectPaths.clear();
  for(const auto& path:Module::getModulePaths()) effectPaths.push_back(fs::u8path(path));
  if(!plugin.empty()&&std::find(effectPaths.begin(),effectPaths.end(),plugin)==effectPaths.end())
    effectPaths.push_back(plugin);
  std::stable_sort(effectPaths.begin(),effectPaths.end(),[](const fs::path& a,const fs::path& b) {
    return CompareStringOrdinal(a.filename().c_str(),-1,b.filename().c_str(),-1,TRUE)==CSTR_LESS_THAN;
  });
  SendMessageW(effects,CB_RESETCONTENT,0,0);
  for(const auto& path:effectPaths)
  {
    const auto name=path.filename().wstring();
    SendMessageW(effects,CB_ADDSTRING,0,reinterpret_cast<LPARAM>(name.c_str()));
  }
  const auto active=std::find(effectPaths.begin(),effectPaths.end(),plugin);
  if(active!=effectPaths.end()) SendMessageW(effects,CB_SETCURSEL,std::distance(effectPaths.begin(),active),0);
}

fs::path browse(bool effect)
{
  wchar_t path[32768]{};
  OPENFILENAMEW dialog{};
  dialog.lStructSize=sizeof(dialog);dialog.hwndOwner=mainWindow;
  dialog.lpstrFile=path;dialog.nMaxFile=static_cast<DWORD>(std::size(path));
  dialog.lpstrFilter=effect?L"VST3 binary (*.vst3)\0*.vst3\0":L"WAV audio (*.wav)\0*.wav\0";
  dialog.Flags=OFN_FILEMUSTEXIST|OFN_PATHMUSTEXIST|OFN_NOCHANGEDIR;
  return GetOpenFileNameW(&dialog)?fs::path(path):fs::path{};
}

fs::path renderPath()
{
  wchar_t user[32768]{};
  const auto size=GetEnvironmentVariableW(L"USERPROFILE",user,static_cast<DWORD>(std::size(user)));
  if(!size||size>=std::size(user)) throw std::runtime_error("Could not find the user profile.");
  const auto folder=fs::path(user)/L"sounds";
  fs::create_directories(folder);
  return folder/(L"PluginHarness-"+std::to_wstring(GetCurrentProcessId())+L"-"+std::to_wstring(GetTickCount64())+L".wav");
}

void openPlugin(fs::path path)
{
  if(path.empty()) return;
  auto next=std::make_unique<Host>();
  host=nullptr;
  if(!next->open(path,pluginParent)) throw std::runtime_error("The VST3 did not expose an audio effect.");
  host=std::move(next);
  host->fitEditor();
  SetScrollPos(editorViewport,SB_HORZ,0,TRUE);
  SetScrollPos(editorViewport,SB_VERT,0,TRUE);
  layoutEditor(editorViewport);
  wet.clear();
  plugin=std::move(path);
  if(const auto found=std::find(effectPaths.begin(),effectPaths.end(),plugin);found!=effectPaths.end())
    SendMessageW(effects,CB_SETCURSEL,std::distance(effectPaths.begin(),found),0);
  else refreshEffects();
  setStatus(L"Loaded "+plugin.filename().wstring());
}

void execute(Command command)
{
  switch(command)
  {
    case OpenPlugin: openPlugin(browse(true));break;
    case OpenAudio:
      if(auto path=browse(false);!path.empty()){dry=path;wet.clear();SetWindowTextW(audioLabel,path.c_str());}
      break;
    case OpenKey:
      if(auto path=browse(false);!path.empty()){key=path;wet.clear();SetWindowTextW(keyLabel,path.c_str());}
      break;
    case ClearKey: key.clear();wet.clear();SetWindowTextW(keyLabel,L"No offline key selected");break;
    case Rescan: refreshEffects();break;
    case Effects:
    {
      const auto index=SendMessageW(effects,CB_GETCURSEL,0,0);
      if(index>=0&&static_cast<size_t>(index)<effectPaths.size()) openPlugin(effectPaths[index]);
      break;
    }
    case Appearance:
      refreshAppearance();
      break;
    case Render:
    {
      if(!host||dry.empty()) throw std::runtime_error("Open a VST3 and choose an input WAV first.");
      const auto input=readWave(dry);
      const auto side=key.empty()?Wave{}:readWave(key);
      const auto output=host->render(input,key.empty()?nullptr:&side);
      const auto path=renderPath();
      writeWave(path,output);
      wet=path;
      setStatus(L"Rendered: "+path.filename().wstring());
      break;
    }
    case Dry: case Wet: case Loop:
    {
      const auto& path=command==Dry?dry:wet;
      if(path.empty()) throw std::runtime_error("Choose or render a WAV first.");
      if(!PlaySoundW(path.c_str(),nullptr,SND_FILENAME|SND_ASYNC|SND_NODEFAULT|(command==Loop?SND_LOOP:0)))
        throw std::runtime_error("Windows could not play this WAV.");
      break;
    }
    case Stop: PlaySoundW(nullptr,nullptr,0);break;
    case Reveal: if(!wet.empty()) ShellExecuteW(mainWindow,L"open",L"explorer.exe",(L"/select,\""+wet.wstring()+L"\"").c_str(),nullptr,SW_SHOW);break;
  }
}

LRESULT CALLBACK windowProc(HWND w,UINT message,WPARAM wp,LPARAM lp)
{
  if(message==WM_ERASEBKGND&&surface)
  {
    RECT client{};
    GetClientRect(w,&client);
    FillRect(reinterpret_cast<HDC>(wp),&client,surface);
    return 1;
  }
  if((message==WM_CTLCOLORSTATIC||message==WM_CTLCOLORLISTBOX)&&surface)
  {
    auto dc=reinterpret_cast<HDC>(wp);
    SetTextColor(dc,theme(text));
    SetBkColor(dc,theme(background));
    return reinterpret_cast<LRESULT>(surface);
  }
  if(message==WM_DRAWITEM)
  {
    const auto& item=*reinterpret_cast<DRAWITEMSTRUCT*>(lp);
    if(item.CtlType==ODT_BUTTON)
    {
      auto fill=CreateSolidBrush(theme(item.itemState&ODS_SELECTED?activeButton:button));
      auto border=CreateSolidBrush(theme(border));
      FillRect(item.hDC,&item.rcItem,fill);
      FrameRect(item.hDC,&item.rcItem,border);
      DeleteObject(fill);
      DeleteObject(border);
      wchar_t label[80]{};
      GetWindowTextW(item.hwndItem,label,80);
      SetTextColor(item.hDC,theme(text));
      SetBkMode(item.hDC,TRANSPARENT);
      auto rect=item.rcItem;
      const auto previousFont=controlFont?SelectObject(item.hDC,controlFont):nullptr;
      DrawTextW(item.hDC,label,-1,&rect,DT_CENTER|DT_VCENTER|DT_SINGLELINE);
      if(previousFont)SelectObject(item.hDC,previousFont);
      if(item.itemState&ODS_FOCUS){InflateRect(&rect,-3,-3);DrawFocusRect(item.hDC,&rect);}
      return TRUE;
    }
  }
  if(message==WM_GETMINMAXINFO)
  {
    auto* limits=reinterpret_cast<MINMAXINFO*>(lp);
    limits->ptMinTrackSize={720,450};
    return 0;
  }
  if(message==WM_SIZE&&wp!=SIZE_MINIMIZED)
  {
    if(editorViewport)
      SetWindowPos(editorViewport,nullptr,Inset,EditorTop,std::max(0,LOWORD(lp)-2*Inset),
                   std::max(0,HIWORD(lp)-EditorTop-FooterHeight),SWP_NOZORDER|SWP_NOACTIVATE);
    for(const auto& [child,fromBottom]:footer)
    {
      RECT box{};
      GetWindowRect(child,&box);
      POINT origin{box.left,box.top};
      ScreenToClient(w,&origin);
      SetWindowPos(child,nullptr,origin.x,std::max(EditorTop+140,HIWORD(lp)-fromBottom),
                   0,0,SWP_NOSIZE|SWP_NOZORDER|SWP_NOACTIVATE);
    }
    if(host)host->fitEditor();
  }
  if(message==WM_SETTINGCHANGE&&appearance&&SendMessageW(appearance,CB_GETCURSEL,0,0)==0)
    refreshAppearance();
  if(message==WM_COMMAND)
  {
    const auto command=LOWORD(wp);
    if(command<OpenPlugin||command>Appearance) return DefWindowProcW(w,message,wp,lp);
    if(command>=Effects&&HIWORD(wp)!=CBN_SELCHANGE)return 0;
    try {execute(static_cast<Command>(command));}
    catch(const std::exception& error){MessageBoxA(w,error.what(),"Plugin Harness",MB_ICONWARNING);}
    return 0;
  }
  if(message==WM_DESTROY)
  {
    PlaySoundW(nullptr,nullptr,0);
    host=nullptr;
    if(surface) DeleteObject(surface);
    surface=nullptr;
    if(controlFont)DeleteObject(controlFont);
    PostQuitMessage(0);
    return 0;
  }
  return DefWindowProcW(w,message,wp,lp);
}
}

int WINAPI wWinMain(HINSTANCE instance,HINSTANCE,LPWSTR,int show)
{
  SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
  int arguments=0;
  if(auto argv=CommandLineToArgvW(GetCommandLineW(),&arguments))
  {
    if(arguments==5&&std::wstring_view(argv[1])==L"--render")
    {
      try
      {
        Host renderHost;
        if(!renderHost.open(argv[2],nullptr)) throw std::runtime_error("No VST3 audio effect.");
        writeWave(argv[4],renderHost.render(readWave(argv[3]),nullptr));
        LocalFree(argv);
        return 0;
      }
      catch(const std::exception&) {LocalFree(argv);return 1;}
    }
    LocalFree(argv);
  }
  const wchar_t* windowClass=L"PluginHarnessWindow";
  WNDCLASSW wc{};
  wc.lpfnWndProc=windowProc;wc.hInstance=instance;wc.lpszClassName=windowClass;
  wc.hCursor=LoadCursorW(nullptr,IDC_ARROW);wc.hbrBackground=GetSysColorBrush(COLOR_WINDOW);
  RegisterClassW(&wc);
  RECT desktop{0,0,1000,740};
  SystemParametersInfoW(SPI_GETWORKAREA,0,&desktop,0);
  const auto width=std::min(1000L,desktop.right-desktop.left);
  const auto height=std::min(740L,desktop.bottom-desktop.top);
  mainWindow=CreateWindowW(windowClass,L"Plugin Harness for Windows",WS_OVERLAPPEDWINDOW|WS_CLIPCHILDREN,
    desktop.left+(desktop.right-desktop.left-width)/2,desktop.top+(desktop.bottom-desktop.top-height)/2,
    width,height,nullptr,nullptr,instance,nullptr);
  if(!mainWindow) return 1;
  LOGFONTW font{};
  const auto defaultFont=GetStockObject(DEFAULT_GUI_FONT);
  if(GetObjectW(defaultFont,sizeof(font),&font))
  {
    font.lfQuality=CLEARTYPE_QUALITY;
    controlFont=CreateFontIndirectW(&font);
  }
  const auto widget=[&](const wchar_t* kind,const wchar_t* label,DWORD style,int x,int y,int width,int height,int id=0) {
    auto window=CreateWindowW(kind,label,WS_CHILD|WS_VISIBLE|style,x,y,width,height,mainWindow,
                              reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)),instance,nullptr);
    SendMessageW(window,WM_SETFONT,reinterpret_cast<WPARAM>(controlFont?controlFont:defaultFont),TRUE);
    return window;
  };
  const auto button=[&](const wchar_t* label,int x,int y,int width,Command id) {
    return widget(L"BUTTON",label,WS_TABSTOP|BS_OWNERDRAW,x,y,width,26,id);
  };
  widget(L"STATIC",L"Audio effect",SS_CENTERIMAGE,Inset,15,83,27);
  effects=widget(L"COMBOBOX",L"",CBS_DROPDOWNLIST|WS_TABSTOP|WS_VSCROLL,106,15,280,250,Effects);
  button(L"Rescan",394,15,67,Rescan);
  appearance=widget(L"COMBOBOX",L"",CBS_DROPDOWNLIST|WS_TABSTOP,469,15,91,125,Appearance);
  for(const auto* label:{L"System",L"Light",L"Dark"})
    SendMessageW(appearance,CB_ADDSTRING,0,reinterpret_cast<LPARAM>(label));
  SendMessageW(appearance,CB_SETCURSEL,0,0);
  button(L"Browse VST3\u2026",568,15,105,OpenPlugin);
  button(L"Choose WAV\u2026",Inset,49,110,OpenAudio);
  audioLabel=widget(L"STATIC",L"No WAV selected",SS_CENTERIMAGE|SS_PATHELLIPSIS,138,49,520,26);
  button(L"Choose key WAV\u2026",Inset,82,128,OpenKey);
  button(L"Clear key",154,82,76,ClearKey);
  keyLabel=widget(L"STATIC",L"No offline key selected",SS_CENTERIMAGE|SS_PATHELLIPSIS,240,82,418,26);
  widget(L"STATIC",L"Plugin controls",SS_CENTERIMAGE,Inset,120,250,26);
  WNDCLASSW viewportClass{};
  viewportClass.lpfnWndProc=editorViewportProc;
  viewportClass.hInstance=instance;
  viewportClass.lpszClassName=L"PluginHarnessEditorViewport";
  viewportClass.hbrBackground=GetSysColorBrush(COLOR_WINDOW);
  RegisterClassW(&viewportClass);
  editorViewport=CreateWindowExW(WS_EX_CLIENTEDGE,viewportClass.lpszClassName,L"",
    WS_CHILD|WS_VISIBLE|WS_CLIPCHILDREN|WS_HSCROLL|WS_VSCROLL,Inset,EditorTop,1,1,mainWindow,nullptr,instance,nullptr);
  pluginParent=CreateWindowW(L"STATIC",L"",WS_CHILD|WS_VISIBLE|WS_CLIPCHILDREN,
    0,0,1,1,editorViewport,nullptr,instance,nullptr);
  footer={
    {button(L"Render WAV",Inset,0,98,Render),100},
    {button(L"Play Dry",124,0,79,Dry),100},
    {button(L"Play Processed",211,0,112,Wet),100},
    {button(L"Stop",331,0,63,Stop),100},
    {button(L"Show Output",402,0,99,Reveal),100},
    {button(L"Loop Processed",Inset,0,125,Loop),66}
  };
  status=widget(L"STATIC",L"Open a VST3 to inspect or render.",SS_CENTERIMAGE,Inset,0,660,22);
  footer.emplace_back(status,32);
  refreshAppearance();
  refreshEffects();
  ShowWindow(mainWindow,show==SW_HIDE?SW_SHOWNORMAL:show);
  RECT client{};
  GetClientRect(mainWindow,&client);
  SendMessageW(mainWindow,WM_SIZE,SIZE_RESTORED,MAKELPARAM(client.right,client.bottom));
  int argc=0;
  if(auto argv=CommandLineToArgvW(GetCommandLineW(),&argc))
  {
    try {if(argc>1) openPlugin(argv[1]);}
    catch(const std::exception& error){MessageBoxA(mainWindow,error.what(),"Plugin Harness",MB_ICONWARNING);}
    LocalFree(argv);
  }
  MSG message{};
  while(GetMessageW(&message,nullptr,0,0)>0)
  {
    TranslateMessage(&message);
    DispatchMessageW(&message);
  }
  return static_cast<int>(message.wParam);
}
