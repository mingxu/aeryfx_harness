#pragma once

#import <AppKit/AppKit.h>

#include <memory>
#include <vector>

struct VST3Effect
{
  NSString* path;
  NSString* classID;
  NSString* name;
  NSString* vendor;
};

std::vector<VST3Effect> InstalledVST3Effects();

class VST3Host
{
public:
  static std::unique_ptr<VST3Host> Open(const VST3Effect& effect, NSString** error);
  ~VST3Host();

  NSSize editorSize();
  bool attachEditor(NSView* container, void (^resized)(NSSize));
  NSArray<NSDictionary*>* parameters() const;
  NSDictionary* parameter(uint32_t id) const;
  NSDictionary* setParameter(uint32_t id, double value);

  NSDictionary* state() const;
  void restoreState(NSDictionary* state);
  bool beginRender(double sampleRate, uint32_t channels, uint32_t blockFrames, uint32_t keyChannels = 0);
  void endRender();
  bool process(float* const* input, float* const* output, uint32_t frames, int64_t position, float* const* key = nullptr);
  double tailSeconds(double sampleRate) const;

private:
  struct Impl;
  explicit VST3Host(std::unique_ptr<Impl> impl);
  std::unique_ptr<Impl> mImpl;
};
